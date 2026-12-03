import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    func installBuiltins() throws {
        // 1. Math namespace
        let mathPtr = try allocObjectCell(inlineCap: 16, proto: objectProto, oldGen: true)
        let mathObj = JSValue.object(mathPtr)
        try setProperty(mathObj, atomId: internAtom("PI"), value: .number(.pi))
        try setProperty(mathObj, atomId: internAtom("floor"), value: try registerNativeFunction { vm, _, args in
            .number(floor(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("ceil"), value: try registerNativeFunction { vm, _, args in
            .number(ceil(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("round"), value: try registerNativeFunction { vm, _, args in
            .number(floor((args.isEmpty ? .nan : vm.toNumber(args[0])) + 0.5))
        })
        try setProperty(mathObj, atomId: internAtom("abs"), value: try registerNativeFunction { vm, _, args in
            .number(abs(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("sqrt"), value: try registerNativeFunction { vm, _, args in
            .number(sqrt(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("sin"), value: try registerNativeFunction { vm, _, args in
            .number(sin(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("cos"), value: try registerNativeFunction { vm, _, args in
            .number(cos(args.isEmpty ? .nan : vm.toNumber(args[0])))
        })
        try setProperty(mathObj, atomId: internAtom("min"), value: try registerNativeFunction { vm, _, args in
            var m = Double.infinity
            for a in args {
                let n = vm.toNumber(a)
                if n.isNaN { return .nan }
                if n < m { m = n }
            }
            return .number(m)
        })
        try setProperty(mathObj, atomId: internAtom("max"), value: try registerNativeFunction { vm, _, args in
            var m = -Double.infinity
            for a in args {
                let n = vm.toNumber(a)
                if n.isNaN { return .nan }
                if n > m { m = n }
            }
            return .number(m)
        })
        try setProperty(mathObj, atomId: internAtom("imul"), value: try registerNativeFunction { vm, _, args in
            let a = args.count > 0 ? ch_f64_to_i32(vm.toNumber(args[0])) : 0
            let b = args.count > 1 ? ch_f64_to_i32(vm.toNumber(args[1])) : 0
            return .number(Double(a &* b))
        })
        try setGlobal("Math", mathObj)

        // 2. console.log
        let consolePtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let consoleObj = JSValue.object(consolePtr)
        try setProperty(consoleObj, atomId: internAtom("log"), value: try registerNativeFunction { vm, _, args in
            let line = args.map { vm.toDisplayString($0) }.joined(separator: " ")
            vm.consoleOutput.append(line)
            vm.onConsoleLog?(line)
            return .undefined
        })
        try setGlobal("console", consoleObj)

        // 3. ArrayBuffer & TypedArray constructors
        try setGlobal("ArrayBuffer", try registerNativeFunction({ vm, _, args in
            let len = args.isEmpty ? 0 : max(0, Int(vm.toNumber(args[0])))
            return try vm.allocArrayBuffer(byteLength: len)
        }, isConstructor: true))

        try setGlobal("Uint8Array", try registerNativeFunction({ vm, _, args in
            let len = args.isEmpty ? 0 : max(0, Int(vm.toNumber(args[0])))
            return try vm.allocTypedArray(kind: UInt16(CH_TA_UINT8), length: len).typedArray
        }, isConstructor: true))

        try setGlobal("Int32Array", try registerNativeFunction({ vm, _, args in
            let len = args.isEmpty ? 0 : max(0, Int(vm.toNumber(args[0])))
            return try vm.allocTypedArray(kind: UInt16(CH_TA_INT32), length: len).typedArray
        }, isConstructor: true))

        try setGlobal("Float64Array", try registerNativeFunction({ vm, _, args in
            let len = args.isEmpty ? 0 : max(0, Int(vm.toNumber(args[0])))
            return try vm.allocTypedArray(kind: UInt16(CH_TA_FLOAT64), length: len).typedArray
        }, isConstructor: true))

        try setGlobal("Array", try registerNativeFunction({ vm, _, args in
            if args.count == 1, let n = args[0].asNumber, n >= 0 {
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
            let arr = try vm.allocArray(capacity: max(args.count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = vm.pushTempRoot(arr)
            var argRoots: [Int] = []
            for a in args { argRoots.append(vm.pushTempRoot(a)) }
            defer { vm.popTempRoots(to: mark) }
            for r in argRoots {
                try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: vm.tempRoot(at: r))
            }
            return vm.tempRoot(at: mark)
        }, isConstructor: true))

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

        // 4. Array.prototype methods
        let arrProtoVal = JSValue.object(arrayProto)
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
            guard thisVal.isObject, let ptr = thisVal.asPtr, !args.isEmpty else {
                return try vm.allocArray(capacity: 0)
            }
            let mark = vm.pushTempRoot(thisVal)
            let cbIdx = vm.pushTempRoot(args[0])
            let len = Int(vm.heap.rawPtr(ptr).load(as: ChCellHeader.self).extra)
            let outArr = try vm.allocArray(capacity: len, elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
            let outIdx = vm.pushTempRoot(outArr)
            defer { vm.popTempRoots(to: mark) }
            for i in 0..<len {
                var elemRaw: UInt64 = CH_ETAG_UNDEFINED
                _ = ch_get_elem_fast(vm.statePtr, vm.statePtr.pointee.cageBase, vm.tempRoot(at: mark).raw, JSValue.number(Double(i)).raw, &elemRaw)
                let mapped = try vm.call(vm.tempRoot(at: cbIdx), thisVal: .undefined, args: [JSValue(raw: elemRaw), .number(Double(i))])
                try vm.arrayPush(arrayVal: vm.tempRoot(at: outIdx), element: mapped)
            }
            return vm.tempRoot(at: outIdx)
        })

        // 5. String.prototype methods
        let strProtoVal = JSValue.object(stringProto)
        try setProperty(strProtoVal, atomId: internAtom("charCodeAt"), value: try registerNativeFunction { vm, thisVal, args in
            guard let buf = vm.readStringBytes(thisVal) else { return .nan }
            let idx = args.isEmpty ? 0 : Int(vm.toNumber(args[0]))
            guard idx >= 0 && idx < buf.count else { return .nan }
            return .number(Double(buf[idx]))
        })
        try setProperty(strProtoVal, atomId: internAtom("slice"), value: try registerNativeFunction { vm, thisVal, args in
            guard let s = vm.readString(thisVal) else { return try vm.allocString("") }
            let chars = Array(s)
            let n = chars.count
            var start = args.count > 0 ? Int(vm.toNumber(args[0])) : 0
            var end = args.count > 1 && !args[1].isUndefined ? Int(vm.toNumber(args[1])) : n
            if start < 0 { start = max(n + start, 0) }
            if end < 0 { end = max(n + end, 0) }
            start = min(start, n)
            end = min(end, n)
            if start >= end { return try vm.allocString("") }
            return try vm.allocString(String(chars[start..<end]))
        })

        // 6. Object (with `.prototype = objectProto` so `x instanceof Object` works everywhere)
        let objCtorPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let objCtor = JSValue.object(objCtorPtr)
        try setProperty(objCtor, atomId: internAtom("prototype"), value: .object(objectProto))
        try setProperty(objCtor, atomId: internAtom("keys"), value: try registerNativeFunction { vm, _, args in
            guard let arg = args.first, arg.isObject, let ptr = arg.asPtr, !ptr.isNull else {
                return try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT else {
                return try vm.allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            }
            let entries = vm.shapes.orderedEntries(of: hdr.extra)
            let arr = try vm.allocArray(capacity: entries.count, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = vm.pushTempRoot(arr)
            defer { vm.popTempRoots(to: mark) }
            for (atomId, _) in entries {
                let s = try vm.allocString(vm.atomName(atomId))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: mark), element: s)
            }
            return vm.tempRoot(at: mark)
        })
        try setGlobal("Object", objCtor)

        // 7. JSON (native C11 JSON.parse & JSON.stringify)
        try installJSONBuiltin()
    }
}
