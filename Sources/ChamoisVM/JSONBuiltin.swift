import CChamoisABI
import ChamoisCore
import Foundation

extension JSVM {
    private static func recoverJsonVM(_ state: UnsafeMutablePointer<ChVmState>?) -> JSVM {
        Unmanaged<JSVM>.fromOpaque(state!.pointee.swiftVm!).takeUnretainedValue()
    }

    private static let jsonHostOps: ChJsonHostOps = {
        var ops = ChJsonHostOps()

        ops.allocBytes = { state, byteSize, outIsOld in
            let vm = recoverJsonVM(state)
            vm.syncFromC()
            do {
                let ptr = try vm.heap.alloc(bytes: Int(byteSize), roots: vm)
                outIsOld?.pointee = vm.heap.isInNursery(ptr.raw) ? 0 : 1
                vm.syncToC()
                return ptr.raw
            } catch {
                vm.syncToC()
                return 0
            }
        }

        ops.shapeTransition = { state, parentShapeId, keyBytes, keyLen, outNextShape, outSlot in
            let vm = recoverJsonVM(state)
            let key: String
            if keyLen == 0 || keyBytes == nil {
                key = ""
            } else {
                key = String(decoding: UnsafeBufferPointer(start: keyBytes!, count: Int(keyLen)), as: UTF8.self)
            }
            let atomId = vm.internAtom(key)
            let (nextShape, slot) = vm.shapes.transitionAdd(
                from: parentShapeId, atomId: atomId, inlineCap: UInt16(CH_JSON_OBJ_INLINE_MAX)
            )
            // The parser keeps the shape of an object in a C local until the object is complete.
            let pinCount = vm.shapes.dictionaryPinCount
            if ShapeTable.isDictionary(nextShape) { vm.shapes.pinDictionary(nextShape) }
            outNextShape?.pointee = nextShape
            outSlot?.pointee = slot
            return Int32(vm.shapes.dictionaryPinCount - pinCount)
        }

        ops.releaseShapes = { state, count in
            let vm = recoverJsonVM(state)
            vm.shapes.unpinDictionaries(to: vm.shapes.dictionaryPinCount - Int(count))
        }

        ops.shapeDescribe = { state, shapeId, ctx, addProp, outHasToJSON in
            guard let addProp else { return -1 }
            let vm = recoverJsonVM(state)
            if vm.shapes.hasLazyProps(shapeId) ||
               vm.shapes.lookupSlot(shapeId: shapeId, atomId: vm.internAtom(JSVM.symPrim)) != nil ||
               vm.shapes.lookupSlot(shapeId: shapeId, atomId: vm.internAtom(JSVM.symRawJSON)) != nil {
                return -1
            }
            // The elements of an `arguments` object with links to the parameters are in other cells.
            if vm.mappedArgAtoms.contains(where: { vm.shapes.lookupSlot(shapeId: shapeId, atomId: $0) != nil }) {
                return -1
            }
            let entries = vm.shapes.orderedEntries(of: shapeId, enumerableOnly: true)
            // A descriptor has 16-bit slots. Only a dictionary shape can have a larger slot, and
            // then the generic serializer takes the value.
            if ShapeTable.isDictionary(shapeId), entries.contains(where: { $0.1 > UInt32(UInt16.max) }) {
                return -1
            }
            if vm.shapes.lookupSlot(shapeId: shapeId, atomId: vm.internAtom("toJSON")) != nil {
                outHasToJSON?.pointee = 1
            }
            var idxProps: [(index: UInt32, atom: UInt32, slot: UInt32)] = []
            var strProps: [(atom: UInt32, slot: UInt32)] = []
            strProps.reserveCapacity(entries.count)
            for (atomId, slot) in entries {
                if vm.atomTable.isSpecialPrefixAtom(atomId) {
                    let name = vm.atomName(atomId)
                    if name.hasPrefix(JSVM.symPrefix) || name.hasPrefix(JSVM.privPrefix) || name.hasPrefix(JSVM.internalPrefix) {
                        continue
                    }
                }
                if let idx = vm.atomTable.parseCanonicalArrayIndex(atomId) {
                    idxProps.append((idx, atomId, slot))
                } else {
                    strProps.append((atomId, slot))
                }
            }
            if idxProps.count > 1 {
                idxProps.sort { $0.index < $1.index }
            }
            for (atomId, slot) in idxProps.map({ ($0.atom, $0.slot) }) + strProps {
                var name = vm.atomName(atomId)
                name.withUTF8 { buf in
                    addProp(ctx, buf.baseAddress, UInt32(buf.count), atomId, slot)
                }
            }
            return 0
        }

        ops.shapeLacksToJSON = { state, shapeId in
            let vm = recoverJsonVM(state)
            return !vm.shapes.hasLazyProps(shapeId)
                && vm.shapes.lookupSlot(shapeId: shapeId, atomId: vm.internAtom("toJSON")) == nil ? 1 : 0
        }

        ops.getProperty = { state, objRaw, key, keyKind, outVal in
            recoverJsonVM(state).runJSONCallback(outVal) { vm, _ in
                let atomId = keyKind == CH_JSON_KEY_INDEX ? vm.internAtom(String(key)) : key
                return try vm.getPropertyThrowing(JSValue(raw: objRaw), atomId: atomId)
            }
        }

        ops.applyToJSON = { state, valRaw, key, keyKind, outVal in
            recoverJsonVM(state).runJSONCallback(outVal) { vm, _ in
                let mark = vm.pushTempRoot(JSValue(raw: valRaw))
                defer { vm.popTempRoots(to: mark) }
                let method = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("toJSON"))
                guard vm.isCallable(method) else { return vm.tempRoot(at: mark) }
                let methodIdx = vm.pushTempRoot(method)
                let keyVal: JSValue
                switch keyKind {
                case CH_JSON_KEY_ATOM: keyVal = try vm.allocStringFromAtom(key)
                case CH_JSON_KEY_INDEX: keyVal = try vm.allocString(String(key))
                default: keyVal = try vm.allocString("")
                }
                return try vm.call(vm.tempRoot(at: methodIdx), thisVal: vm.tempRoot(at: mark), args: [keyVal])
            }
        }

        ops.serializeValue = { state, valRaw, depth, outText in
            recoverJsonVM(state).runJSONCallback(outText) { vm, parents in
                let mark = vm.pushTempRoot(JSValue(raw: valRaw))
                defer { vm.popTempRoots(to: mark) }
                var active = Array(parents)
                let text = try vm.serializeWithReplacer(
                    holderIdx: mark,
                    key: "",
                    val: vm.tempRoot(at: mark),
                    appliesToJSON: false,
                    isFunc: false,
                    repIdx: mark,
                    allowedKeys: nil,
                    space: vm.jsonSpace,
                    depth: Int(depth),
                    active: &active
                )
                guard let text else { return .undefined }
                return try vm.allocString(text)
            }
        }

        ops.keepError = { state, status, message in
            let vm = recoverJsonVM(state)
            let error = vm.jsonStringifyError(status: status, message: String(cString: message!))
            vm.jsonKeptError = (error, isThrownValue: status == CH_JSON_ERR_THROWN && vm.hasPendingJSException)
        }

        return ops
    }()

    /// The same callbacks for `ChVmState.jsonHost`, which C code reads. All VMs use one copy.
    nonisolated(unsafe) static let jsonHostPointer: UnsafePointer<ChJsonHostOps> = {
        let pointer = UnsafeMutablePointer<ChJsonHostOps>.allocate(capacity: 1)
        pointer.initialize(to: jsonHostOps)
        return UnsafePointer(pointer)
    }()

    /// The error of a `ch_json_stringify` call that ended with `status`.
    private func jsonStringifyError(status: Int32, message: String) -> Error {
        if status == CH_JSON_ERR_THROWN, let error = jsonCallbackError {
            jsonCallbackError = nil
            return error
        }
        switch status {
        case CH_JSON_ERR_OOM: return HeapError.outOfMemory
        case CH_JSON_ERR_CIRCULAR: return VMError.jsException("TypeError: \(message)")
        case CH_JSON_ERR_DEPTH: return VMError.jsException("RangeError: \(message)")
        default: return VMError.jsException("Error: \(message.isEmpty ? "JSON.stringify failed" : message)")
        }
    }

    /// Runs the body of a `JSON.stringify` callback that can run script code or a GC. The error of
    /// the body stays in `jsonCallbackError` until the C writer returns.
    ///
    /// During the call, the objects that the writer is in the middle of are in `tempRoots`: the
    /// script code can call `JSON.stringify` again, and that call puts its own roots into
    /// `cTempRoots`. The body gets the indexes of these roots.
    private func runJSONCallback(
        _ outVal: UnsafeMutablePointer<UInt64>?,
        _ body: (JSVM, Range<Int>) throws -> JSValue
    ) -> Int32 {
        syncFromC()
        let cRoots = statePtr.pointee.cTempRoots
        let count = cRoots == nil ? 0 : Int(statePtr.pointee.cTempRootCount)
        let mark = tempRoots.count
        for i in 0..<count { _ = pushTempRoot(JSValue(raw: cRoots![i])) }
        statePtr.pointee.cTempRootCount = 0
        defer {
            for i in 0..<count { cRoots![i] = tempRoot(at: mark + i).raw }
            popTempRoots(to: mark)
            statePtr.pointee.cTempRoots = cRoots
            statePtr.pointee.cTempRootCount = UInt32(count)
            syncToC()
        }
        do {
            outVal?.pointee = try body(self, mark..<(mark + count)).raw
            return 0
        } catch {
            jsonCallbackError = error
            return -1
        }
    }

    /// Parse a JSON string value directly into Chamois heap values via C11 `ch_json_parse`.
    public func jsonParse(_ inputVal: JSValue, reviver: JSValue = .undefined) throws -> JSValue {
        try withBoundary {
            if validateForeignValues {
                try validateValue(inputVal)
                try validateValue(reviver)
            }
            return try jsonParseLocked(inputVal, reviver: reviver)
        }
    }

    private func jsonParseLocked(_ inputVal: JSValue, reviver: JSValue) throws -> JSValue {
        let revMark = pushTempRoot(reviver)
        defer { popTempRoots(to: revMark) }

        let strVal: JSValue
        if inputVal.isString && !isSymbolValue(inputVal) {
            strVal = inputVal
        } else {
            strVal = try allocString(try toJSString(inputVal))
        }

        let mark = pushTempRoot(strVal)
        let revIdx = revMark

        syncToC()
        var outRaw: UInt64 = CH_ETAG_UNDEFINED
        var errBuf = [CChar](repeating: 0, count: 256)
        var ops = Self.jsonHostOps
        let status = ch_json_parse(
            statePtr,
            tempRoot(at: mark).raw,
            &ops,
            &outRaw,
            &errBuf,
            UInt32(errBuf.count)
        )
        syncFromC()

        if status != CH_JSON_OK {
            let msg = Self.decodeCString(errBuf)
            if status == CH_JSON_ERR_OOM {
                throw HeapError.outOfMemory
            }
            throw VMError.jsException("SyntaxError: \(msg.isEmpty ? "Invalid JSON" : msg)")
        }

        let parsed = JSValue(raw: outRaw)
        let rev = tempRoot(at: revIdx)
        if isCallable(rev) {
            let rawText = readString(tempRoot(at: mark)) ?? ""
            return try applyJsonReviver(parsed, reviver: rev, rawText: rawText)
        }
        return parsed
    }

    /// Serialize a JS value into a JSON string via C11 `ch_json_stringify`.
    public func jsonStringify(
        _ value: JSValue,
        replacer: JSValue = .undefined,
        space: JSValue = .undefined
    ) throws -> JSValue {
        try withBoundary {
            if validateForeignValues {
                try validateValue(value)
                try validateValue(replacer)
                try validateValue(space)
            }
            return try jsonStringifyLocked(value, replacer: replacer, space: space)
        }
    }

    private func jsonStringifyLocked(
        _ value: JSValue,
        replacer: JSValue,
        space: JSValue
    ) throws -> JSValue {
        let mark = pushTempRoot(value)
        let repIdx = pushTempRoot(replacer)
        let spIdx = pushTempRoot(space)
        defer { popTempRoots(to: mark) }

        let hasFuncReplacer = isCallable(tempRoot(at: repIdx))
        let hasArrayReplacer = try !hasFuncReplacer && isArrayThrowing(tempRoot(at: repIdx))
        let spaceStr = try computeJsonSpace(tempRoot(at: spIdx))

        if hasFuncReplacer || hasArrayReplacer {
            return try jsonStringifyWithReplacer(tempRoot(at: mark), replacer: tempRoot(at: repIdx), space: spaceStr)
        }

        let outerSpace = jsonSpace
        jsonSpace = spaceStr
        statePtr.pointee.jsonHasSpace = spaceStr.isEmpty ? 0 : 1
        defer {
            jsonSpace = outerSpace
            statePtr.pointee.jsonHasSpace = outerSpace.isEmpty ? 0 : 1
        }
        syncToC()
        var outRaw: UInt64 = CH_ETAG_UNDEFINED
        var errBuf = [CChar](repeating: 0, count: 256)
        var ops = Self.jsonHostOps
        var spaceCopy = spaceStr
        let status: Int32 = spaceCopy.withUTF8 { buf in
            ch_json_stringify(
                statePtr,
                tempRoot(at: mark).raw,
                buf.baseAddress,
                UInt32(buf.count),
                &ops,
                &outRaw,
                &errBuf,
                UInt32(errBuf.count),
                nil
            )
        }
        syncFromC()

        if status != CH_JSON_OK {
            throw jsonStringifyError(status: status, message: Self.decodeCString(errBuf))
        }
        return JSValue(raw: outRaw)
    }

    func installJSONBuiltin() throws {
        let jsonPtr = try allocObjectCell(inlineCap: 4, proto: objectProto, oldGen: true)
        let jsonObj = JSValue.object(jsonPtr)

        let parseFn = try registerNativeFunction({ vm, _, args in
            let textVal = args.count > 0 ? args[0] : .undefined
            let reviver = args.count > 1 ? args[1] : .undefined
            return try vm.jsonParse(textVal, reviver: reviver)
        }, name: "parse", length: 2)
        setNativeFastKind(parseFn, CH_NATIVE_FAST_JSON_PARSE)
        try defineBuiltin(jsonObj, name: "parse", value: parseFn, attrs: .builtinMethod)

        let stringifyFn = try registerNativeFunction({ vm, _, args in
            // The interpreter ran this call in C (ch_interp_json_builtin), and it ended with an error.
            if let (error, isThrownValue) = vm.jsonKeptError {
                vm.jsonKeptError = nil
                vm.hasPendingJSException = isThrownValue
                throw error
            }
            let val = args.count > 0 ? args[0] : .undefined
            let replacer = args.count > 1 ? args[1] : .undefined
            let space = args.count > 2 ? args[2] : .undefined
            return try vm.jsonStringify(val, replacer: replacer, space: space)
        }, name: "stringify", length: 3)
        setNativeFastKind(stringifyFn, CH_NATIVE_FAST_JSON_STRINGIFY)
        try defineBuiltin(jsonObj, name: "stringify", value: stringifyFn, attrs: .builtinMethod)

        let rawJSONFn = try registerNativeFunction({ vm, _, args in
            let arg = args.isEmpty ? .undefined : args[0]
            let text = try vm.toJSString(arg)
            guard !text.isEmpty else {
                throw VMError.jsException("SyntaxError: JSON.rawJSON text cannot be empty")
            }
            let first = text.utf8.first!
            let last = text.utf8.last!
            func isJsonWs(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
            if isJsonWs(first) || isJsonWs(last) {
                throw VMError.jsException("SyntaxError: JSON.rawJSON text cannot have leading or trailing whitespace")
            }
            if first == 0x7B /* '{' */ || first == 0x5B /* '[' */ {
                throw VMError.jsException("SyntaxError: JSON.rawJSON does not allow objects or arrays")
            }
            let strVal = try vm.allocString(text)
            let mark = vm.pushTempRoot(strVal)
            defer { vm.popTempRoots(to: mark) }
            // Validate syntax using ch_json_parse
            let parsed = try vm.jsonParse(vm.tempRoot(at: mark))
            if parsed.isObject {
                throw VMError.jsException("SyntaxError: JSON.rawJSON does not allow objects or arrays")
            }
            let objPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let objIdx = vm.pushTempRoot(.object(objPtr))
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: vm.internAtom("rawJSON"), value: vm.tempRoot(at: mark), attrs: [.enumerable])
            try vm.defineOwnProperty(vm.tempRoot(at: objIdx), atomId: vm.internAtom(JSVM.symRawJSON), value: .bool(true), attrs: .builtinConst)
            if let curPtr = vm.tempRoot(at: objIdx).asPtr {
                vm.heap.rawPtr(curPtr).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)
            }
            return vm.tempRoot(at: objIdx)
        }, name: "rawJSON", length: 1)
        try defineBuiltin(jsonObj, name: "rawJSON", value: rawJSONFn, attrs: .builtinMethod)

        let isRawJSONFn = try registerNativeFunction({ vm, _, args in
            guard let val = args.first, val.isObject else { return .bool(false) }
            return .bool(vm.hasOwnProperty(val, key: JSVM.symRawJSON))
        }, name: "isRawJSON", length: 1)
        try defineBuiltin(jsonObj, name: "isRawJSON", value: isRawJSONFn, attrs: .builtinMethod)

        let tagStr = try allocString("JSON", oldGen: true)
        try defineBuiltin(jsonObj, name: JSVM.symToStringTag, value: tagStr, attrs: .builtinMeta)

        try defineBuiltin(.object(globalObject), name: "JSON", value: jsonObj, attrs: .builtinMethod)
    }

    // MARK: - Helpers for optional reviver / replacer / space

    private static func decodeCString(_ buf: [CChar]) -> String {
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func computeJsonSpace(_ space: JSValue) throws -> String {
        var sp = space
        if sp.isObject, hasOwnProperty(sp, key: JSVM.symPrim) {
            let pv = getProperty(sp, atomId: internAtom(JSVM.symPrim))
            if pv.isNumber {
                sp = .number(try toNumberThrowing(sp))
            } else if pv.isString {
                sp = try allocString(try toJSString(sp))
            }
        }
        if let n = sp.asNumber, n.isFinite {
            let count = min(max(Int(n), 0), 10)
            return count > 0 ? String(repeating: " ", count: count) : ""
        }
        if sp.isString, let s = readString(sp) {
            return String(s.prefix(10))
        }
        return ""
    }

    private enum JsonSourceNode {
        case primitive(String)
        case array([JsonSourceNode])
        case object([(String, JsonSourceNode)])
    }

    private static func parseJsonSourceTree(_ text: String) -> JsonSourceNode? {
        let bytes = Array(text.utf8)
        var i = 0
        func skipWS() {
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
            }
        }
        func readStringLiteral() -> (raw: String, decoded: String)? {
            guard i < bytes.count && bytes[i] == 0x22 else { return nil }
            let start = i
            i += 1
            var out: [UInt16] = []
            while i < bytes.count {
                let b = bytes[i]
                if b == 0x22 {
                    i += 1
                    let raw = String(decoding: bytes[start..<i], as: UTF8.self)
                    let dec = String(decoding: out, as: UTF16.self)
                    return (raw, dec)
                }
                if b == 0x5C {
                    i += 1
                    guard i < bytes.count else { return nil }
                    let esc = bytes[i]; i += 1
                    switch esc {
                    case 0x22: out.append(0x22)
                    case 0x5C: out.append(0x5C)
                    case 0x2F: out.append(0x2F)
                    case 0x62: out.append(0x08)
                    case 0x66: out.append(0x0C)
                    case 0x6E: out.append(0x0A)
                    case 0x72: out.append(0x0D)
                    case 0x74: out.append(0x09)
                    case 0x75:
                        guard i + 4 <= bytes.count else { return nil }
                        let hex = String(decoding: bytes[i..<(i + 4)], as: UTF8.self)
                        guard let cp = UInt16(hex, radix: 16) else { return nil }
                        out.append(cp)
                        i += 4
                    default: return nil
                    }
                } else {
                    // Decode UTF-8 char into UTF-16 units
                    let chStart = i
                    if b < 0x80 {
                        out.append(UInt16(b)); i += 1
                    } else {
                        let len = b < 0xE0 ? 2 : (b < 0xF0 ? 3 : 4)
                        guard i + len <= bytes.count else { return nil }
                        let s = String(decoding: bytes[chStart..<(i + len)], as: UTF8.self)
                        out.append(contentsOf: s.utf16)
                        i += len
                    }
                }
            }
            return nil
        }
        func parseVal() -> JsonSourceNode? {
            skipWS()
            guard i < bytes.count else { return nil }
            let b = bytes[i]
            if b == 0x22 {
                guard let (raw, _) = readStringLiteral() else { return nil }
                return .primitive(raw)
            }
            if b == 0x5B {
                i += 1
                var elems: [JsonSourceNode] = []
                skipWS()
                if i < bytes.count && bytes[i] == 0x5D { i += 1; return .array(elems) }
                while i < bytes.count {
                    guard let el = parseVal() else { return nil }
                    elems.append(el)
                    skipWS()
                    if i < bytes.count && bytes[i] == 0x2C { i += 1; continue }
                    if i < bytes.count && bytes[i] == 0x5D { i += 1; return .array(elems) }
                    return nil
                }
                return nil
            }
            if b == 0x7B {
                i += 1
                var props: [(String, JsonSourceNode)] = []
                skipWS()
                if i < bytes.count && bytes[i] == 0x7D { i += 1; return .object(props) }
                while i < bytes.count {
                    skipWS()
                    guard let (_, key) = readStringLiteral() else { return nil }
                    skipWS()
                    guard i < bytes.count && bytes[i] == 0x3A else { return nil }
                    i += 1
                    guard let val = parseVal() else { return nil }
                    props.append((key, val))
                    skipWS()
                    if i < bytes.count && bytes[i] == 0x2C { i += 1; continue }
                    if i < bytes.count && bytes[i] == 0x7D { i += 1; return .object(props) }
                    return nil
                }
                return nil
            }
            let start = i
            while i < bytes.count {
                let c = bytes[i]
                if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x2C || c == 0x5D || c == 0x7D { break }
                i += 1
            }
            guard i > start else { return nil }
            return .primitive(String(decoding: bytes[start..<i], as: UTF8.self))
        }
        return parseVal()
    }

    private enum JsonSnapshot {
        case primitive(valIdx: Int, rawSource: String?)
        case array(valIdx: Int, elems: [JsonSnapshot])
        case object(valIdx: Int, props: [UTF8Key: JsonSnapshot])

        var valIdx: Int {
            switch self {
            case .primitive(let i, _), .array(let i, _), .object(let i, _): return i
            }
        }
    }

    private func buildJsonSnapshot(_ val: JSValue, source: JsonSourceNode?) -> JsonSnapshot {
        let vIdx = pushTempRoot(val)
        if !val.isObject && !val.isClosure {
            let raw: String? = if case .primitive(let s) = source { s } else { nil }
            return .primitive(valIdx: vIdx, rawSource: raw)
        }
        if isArrayValue(val) {
            let len = getArrayLikeLength(val)
            let arrSrcs: [JsonSourceNode]? = if case .array(let xs) = source { xs } else { nil }
            var elems: [JsonSnapshot] = []
            elems.reserveCapacity(len)
            for i in 0..<len {
                let ev = getIndexedElement(tempRoot(at: vIdx), index: i)
                let src = (arrSrcs != nil && i < arrSrcs!.count) ? arrSrcs![i] : nil
                elems.append(buildJsonSnapshot(ev, source: src))
            }
            return .array(valIdx: vIdx, elems: elems)
        }
        var objSrcMap: [UTF8Key: JsonSourceNode] = [:]
        if case .object(let pairs) = source {
            for (k, v) in pairs { objSrcMap[UTF8Key(k)] = v }
        }
        var props: [UTF8Key: JsonSnapshot] = [:]
        if let ptr = val.asPtr, !ptr.isNull {
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_OBJECT {
                let entries = shapes.orderedEntries(of: hdr.extra, enumerableOnly: true)
                for (atomId, _) in entries {
                    let key = UTF8Key(atomName(atomId))
                    let pv = getProperty(tempRoot(at: vIdx), atomId: atomId)
                    props[key] = buildJsonSnapshot(pv, source: objSrcMap[key])
                }
            }
        }
        return .object(valIdx: vIdx, props: props)
    }

    private func applyJsonReviver(_ root: JSValue, reviver: JSValue, rawText: String) throws -> JSValue {
        let rootIdx = pushTempRoot(root)
        let revIdx = pushTempRoot(reviver)
        defer { popTempRoots(to: rootIdx) }
        let holderPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
        let holderIdx = pushTempRoot(.object(holderPtr))
        try defineOwnProperty(tempRoot(at: holderIdx), atomId: internAtom(""), value: tempRoot(at: rootIdx), attrs: .defaultData)
        let srcNode = Self.parseJsonSourceTree(rawText)
        let snapshot = buildJsonSnapshot(tempRoot(at: rootIdx), source: srcNode)
        return try internalizeJsonProperty(holderIdx: holderIdx, name: "", reviverIdx: revIdx, snapshot: snapshot)
    }

    private func createDataPropertyQuiet(_ target: JSValue, key: String, value: JSValue) throws {
        let mark = pushTempRoot(target)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        let descPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
        let descIdx = pushTempRoot(.object(descPtr))
        try setProperty(tempRoot(at: descIdx), atomId: internAtom("value"), value: tempRoot(at: valIdx))
        try setProperty(tempRoot(at: descIdx), atomId: internAtom("writable"), value: .bool(true))
        try setProperty(tempRoot(at: descIdx), atomId: internAtom("enumerable"), value: .bool(true))
        try setProperty(tempRoot(at: descIdx), atomId: internAtom("configurable"), value: .bool(true))
        _ = try definePropertyWithDescriptor(target: tempRoot(at: mark), key: key, desc: tempRoot(at: descIdx), throwOnReject: false)
    }

    private func internalizeJsonProperty(holderIdx: Int, name: String, reviverIdx: Int, snapshot: JsonSnapshot?) throws -> JSValue {
        let holder = tempRoot(at: holderIdx)
        let val = try getPropertyThrowing(holder, atomId: internAtom(name))

        let valMark = pushTempRoot(val)
        defer { popTempRoots(to: valMark) }

        let matchedSnap: JsonSnapshot? = {
            guard let snap = snapshot else { return nil }
            return sameValue(val, tempRoot(at: snap.valIdx)) ? snap : nil
        }()

        let contextPtr = try allocObjectCell(inlineCap: 2, proto: objectProto)
        let contextIdx = pushTempRoot(.object(contextPtr))
        if !val.isObject && !val.isClosure, case .primitive(_, let rawSrc?) = matchedSnap {
            let srcStr = try allocString(rawSrc)
            try defineOwnProperty(tempRoot(at: contextIdx), atomId: internAtom("source"), value: srcStr, attrs: .defaultData)
        }

        let curVal = tempRoot(at: valMark)
        if curVal.isObject || curVal.isClosure {
            let isArr = try isArrayThrowing(curVal)
            if isArr {
                let lenVal = try getPropertyThrowing(tempRoot(at: valMark), atomId: internAtom("length"))
                let len = Int(min(try toLengthThrowing(lenVal), Double(Int.max)))
                let arrSnaps: [JsonSnapshot]? = if case .array(_, let xs) = matchedSnap { xs } else { nil }
                for i in 0..<len {
                    let elemSnap = (arrSnaps != nil && i < arrSnaps!.count) ? arrSnaps![i] : nil
                    let elemKey = String(i)
                    let newElem = try internalizeJsonProperty(holderIdx: valMark, name: elemKey, reviverIdx: reviverIdx, snapshot: elemSnap)
                    let curArr = tempRoot(at: valMark)
                    if newElem.isUndefined {
                        _ = try deletePropertyThrowing(curArr, atomId: internAtom(elemKey))
                    } else {
                        try createDataPropertyQuiet(curArr, key: elemKey, value: newElem)
                    }
                }
            } else {
                let objSnapMap: [UTF8Key: JsonSnapshot]? = if case .object(_, let m) = matchedSnap { m } else { nil }
                let keysArr = try ownPropertyNamesArray(tempRoot(at: valMark), onlyEnumerable: true)
                let keysIdx = pushTempRoot(keysArr)
                let kLen = getArrayLikeLength(keysArr)
                for i in 0..<kLen {
                    let kVal = getIndexedElement(tempRoot(at: keysIdx), index: i)
                    guard let propName = readString(kVal) else { continue }
                    let newElem = try internalizeJsonProperty(holderIdx: valMark, name: propName, reviverIdx: reviverIdx, snapshot: objSnapMap?[UTF8Key(propName)])
                    let curObj = tempRoot(at: valMark)
                    if newElem.isUndefined {
                        _ = try deletePropertyThrowing(curObj, atomId: internAtom(propName))
                    } else {
                        try createDataPropertyQuiet(curObj, key: propName, value: newElem)
                    }
                }
                popTempRoots(to: keysIdx)
            }
        }

        let keyVal = try allocString(name)
        return try call(
            tempRoot(at: reviverIdx),
            thisVal: tempRoot(at: holderIdx),
            args: [keyVal, tempRoot(at: valMark), tempRoot(at: contextIdx)]
        )
    }

    private func jsonStringifyWithReplacer(_ rootVal: JSValue, replacer: JSValue, space: String) throws -> JSValue {
        let valIdx = pushTempRoot(rootVal)
        let repIdx = pushTempRoot(replacer)
        defer { popTempRoots(to: valIdx) }

        var allowedKeys: [String]? = nil
        let isFunc = isCallable(tempRoot(at: repIdx))
        if try !isFunc && isArrayThrowing(tempRoot(at: repIdx)) {
            let lenVal = try getPropertyThrowing(tempRoot(at: repIdx), atomId: internAtom("length"))
            let len = Int(min(try toLengthThrowing(lenVal), Double(Int.max)))
            var seen: Set<UTF8Key> = []
            var list: [String] = []
            for i in 0..<len {
                let ev = try getPropertyThrowing(tempRoot(at: repIdx), atomId: internAtom(String(i)))
                let evIdx = pushTempRoot(ev)
                let s: String?
                if ev.isString {
                    s = readString(ev)
                } else if ev.isNumber {
                    s = toDisplayString(ev)
                } else if ev.isObject && hasOwnProperty(ev, key: JSVM.symPrim) {
                    let pv = getProperty(ev, atomId: internAtom(JSVM.symPrim))
                    if pv.isString || pv.isNumber {
                        s = try toJSString(tempRoot(at: evIdx))
                    } else {
                        s = nil
                    }
                } else {
                    s = nil
                }
                popTempRoots(to: evIdx)
                if let s, seen.insert(UTF8Key(s)).inserted {
                    list.append(s)
                }
            }
            allowedKeys = list
        }

        let holderPtr = try allocObjectCell(inlineCap: 4, proto: objectProto)
        let holderIdx = pushTempRoot(.object(holderPtr))
        try defineOwnProperty(tempRoot(at: holderIdx), atomId: internAtom(""), value: tempRoot(at: valIdx), attrs: .defaultData)

        var activeRootIndices: [Int] = []
        guard let out = try serializeWithReplacer(
            holderIdx: holderIdx,
            key: "",
            val: tempRoot(at: valIdx),
            appliesToJSON: true,
            isFunc: isFunc,
            repIdx: repIdx,
            allowedKeys: allowedKeys,
            space: space,
            depth: 0,
            active: &activeRootIndices
        ) else {
            return .undefined
        }
        return try allocString(out)
    }

    /// SerializeJSONProperty for all kinds of values. `ch_json_stringify` uses it for a value that
    /// the C code cannot write, after the call of `toJSON` (`appliesToJSON` is false then).
    private func serializeWithReplacer(
        holderIdx: Int,
        key: String,
        val initialVal: JSValue,
        appliesToJSON: Bool,
        isFunc: Bool,
        repIdx: Int,
        allowedKeys: [String]?,
        space: String,
        depth: Int,
        active: inout [Int]
    ) throws -> String? {
        let vMark = pushTempRoot(initialVal)
        defer { popTempRoots(to: vMark) }

        var cur = tempRoot(at: vMark)
        if appliesToJSON, cur.isObject || cur.isClosure || isBigIntValue(cur) {
            let toJsonFn = try getPropertyThrowing(cur, atomId: internAtom("toJSON"))
            if isCallable(toJsonFn) {
                let fnIdx = pushTempRoot(toJsonFn)
                let keyVal = try allocString(key)
                cur = try call(tempRoot(at: fnIdx), thisVal: tempRoot(at: vMark), args: [keyVal])
                popTempRoots(to: fnIdx)
                tempRoots[vMark] = cur
            }
        }
        if isFunc {
            let keyVal = try allocString(key)
            cur = try call(tempRoot(at: repIdx), thisVal: tempRoot(at: holderIdx), args: [keyVal, tempRoot(at: vMark)])
            tempRoots[vMark] = cur
        }
        if cur.isObject, hasOwnProperty(cur, key: JSVM.symRawJSON) {
            let rawVal = getProperty(cur, atomId: internAtom("rawJSON"))
            return readString(rawVal)
        }
        if cur.isObject, hasOwnProperty(cur, key: JSVM.symPrim) {
            let pv = getProperty(cur, atomId: internAtom(JSVM.symPrim))
            if pv.isNumber {
                cur = .number(try toNumberThrowing(cur))
                tempRoots[vMark] = cur
            } else if pv.isString {
                cur = try allocString(try toJSString(cur))
                tempRoots[vMark] = cur
            } else if pv.isBool {
                cur = pv
                tempRoots[vMark] = cur
            } else if isBigIntValue(pv) {
                cur = pv
                tempRoots[vMark] = cur
            }
        }

        if cur.isUndefined || cur.isEmpty || isSymbolValue(cur) || isCallable(cur) {
            return nil
        }
        if isBigIntValue(cur) {
            throw VMError.jsException("TypeError: Do not know how to serialize a BigInt")
        }
        if cur.isNull { return "null" }
        if cur == .true { return "true" }
        if cur == .false { return "false" }
        if cur.isNumber || cur.isString {
            let primStr = try jsonStringify(cur)
            return readString(primStr) ?? "null"
        }

        guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else { return "null" }
        if active.contains(where: { tempRoot(at: $0) == cur }) {
            throw VMError.jsException("TypeError: Converting circular structure to JSON")
        }
        if active.count >= 32, nativeStackIsLow() {
            throw VMError.jsException("RangeError: Maximum call stack size exceeded")
        }
        active.append(vMark)
        defer { active.removeLast() }

        let indent = space.isEmpty ? "" : "\n" + String(repeating: space, count: depth + 1)
        let closeIndent = space.isEmpty ? "" : "\n" + String(repeating: space, count: depth)
        let sep = space.isEmpty ? ":" : ": "

        if try isArrayThrowing(tempRoot(at: vMark)) {
            let lenVal = try getPropertyThrowing(tempRoot(at: vMark), atomId: internAtom("length"))
            let len = Int(min(try toLengthThrowing(lenVal), Double(Int.max)))
            if len == 0 { return "[]" }
            var parts: [String] = []
            parts.reserveCapacity(len)
            for i in 0..<len {
                let elemVal = try getPropertyThrowing(tempRoot(at: vMark), atomId: internAtom(String(i)))
                let piece = try serializeWithReplacer(
                    holderIdx: vMark,
                    key: String(i),
                    val: elemVal,
                    appliesToJSON: true,
                    isFunc: isFunc,
                    repIdx: repIdx,
                    allowedKeys: allowedKeys,
                    space: space,
                    depth: depth + 1,
                    active: &active
                ) ?? "null"
                parts.append(piece)
            }
            if space.isEmpty {
                return "[" + parts.joined(separator: ",") + "]"
            }
            return "[" + indent + parts.joined(separator: "," + indent) + closeIndent + "]"
        }

        let keys: [String]
        if let allowedKeys {
            keys = allowedKeys
        } else {
            let keysArr = try ownPropertyNamesArray(tempRoot(at: vMark), onlyEnumerable: true)
            let kIdx = pushTempRoot(keysArr)
            let kLen = getArrayLikeLength(keysArr)
            var list: [String] = []
            list.reserveCapacity(kLen)
            for i in 0..<kLen {
                if let ks = readString(getIndexedElement(tempRoot(at: kIdx), index: i)) {
                    list.append(ks)
                }
            }
            popTempRoots(to: kIdx)
            keys = list
        }
        var parts: [String] = []
        for k in keys {
            let obj = tempRoot(at: vMark)
            let propVal = try getPropertyThrowing(obj, atomId: internAtom(k))
            if let piece = try serializeWithReplacer(
                holderIdx: vMark,
                key: k,
                val: propVal,
                appliesToJSON: true,
                isFunc: isFunc,
                repIdx: repIdx,
                allowedKeys: allowedKeys,
                space: space,
                depth: depth + 1,
                active: &active
            ) {
                let qKey = readString(try jsonStringify(try allocString(k))) ?? "\"\""
                parts.append("\(qKey)\(sep)\(piece)")
            }
        }
        if parts.isEmpty { return "{}" }
        if space.isEmpty {
            return "{" + parts.joined(separator: ",") + "}"
        }
        return "{" + indent + parts.joined(separator: "," + indent) + closeIndent + "}"
    }
}
