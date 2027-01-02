import CChamoisABI
import ChamoisCore

// MARK: - JSI Callback Types & Internal Table Entries

public typealias JsiHostObjectGetFn = @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutableRawPointer,
    UInt32,
    UnsafeMutablePointer<UInt64>
) -> Int32

public typealias JsiHostObjectSetFn = @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutableRawPointer,
    UInt32,
    UInt64
) -> Int32

public typealias JsiHostObjectKeysFn = @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutableRawPointer,
    UnsafeMutablePointer<UInt64>
) -> Int32

public typealias JsiHostObjectReleaseFn = @convention(c) (UnsafeMutableRawPointer) -> Void

public typealias JsiNativeStateReleaseFn = @convention(c) (UnsafeMutableRawPointer) -> Void

public typealias JsiHostFunctionCallFn = @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutableRawPointer,
    UInt64,
    UnsafePointer<UInt64>?,
    UInt32,
    UnsafeMutablePointer<UInt64>
) -> Int32

public typealias JsiHostFunctionReleaseFn = @convention(c) (UnsafeMutableRawPointer) -> Void

struct JsiHostObjectEntry {
    var context: UnsafeMutableRawPointer
    var get: JsiHostObjectGetFn
    var set: JsiHostObjectSetFn
    var keys: JsiHostObjectKeysFn
    var release: JsiHostObjectReleaseFn
}

struct NativeStateEntry {
    var context: UnsafeMutableRawPointer
    var release: JsiNativeStateReleaseFn
}

struct JsiHostFunctionEntry {
    var nameAtomId: UInt32
    /// 0 = bare atom name, 1 = "get " + atom name, 2 = "set " + atom name.
    var namePrefix: UInt8 = 0
    var isClassConstructor: Bool = false
    var allowCallWithoutNew: Bool = true
    var paramCount: Int
    var context: UnsafeMutableRawPointer
    var call: JsiHostFunctionCallFn
    var release: JsiHostFunctionReleaseFn
}

/// Stable generational handle for a JSI `WeakObject` slot in `JSVM`.
public struct WeakObjectHandle: Hashable, Sendable, BitwiseCopyable {
    public let slot: UInt32
    public let generation: UInt32

    @inline(__always)
    public init(slot: UInt32, generation: UInt32) {
        self.slot = slot
        self.generation = generation
    }
}

struct MicrotaskJob {
    var callback: JSValue
    var arg0: JSValue
    var swallowJSException: Bool = false
    var flags: UInt32 = 0
}

// MARK: - Dedicated Symbol Cell (CH_CELL_SYMBOL)

extension JSVM {
    @_spi(ChamoisInternal) public static let internalPrefix = "\u{E002}"
    static let nativeStateAtomName = "\u{E002}@@nativeState"
    static let externalMemoryAtomName = "\u{E002}@@extMem"
    static let collectionIdAtomName = "\u{E002}@@collectionId"
    static let promiseStateAtomName = "\u{E002}@@promiseState"
    static let promiseResultAtomName = "\u{E002}@@promiseResult"
    static let promiseReactionsAtomName = "\u{E002}@@promiseReactions"

    /// Allocate a dedicated `ChSymbolCell` under `CH_PTAG_CELL` with a pre-interned `atomId`.
    public func allocSymbol(
        description: String?,
        isRegistered: Bool = false,
        wellKnownAtom: String? = nil,
        oldGen: Bool = false
    ) throws -> JSValue {
        try withBoundary {
            try allocSymbolLocked(
                description: description,
                isRegistered: isRegistered,
                wellKnownAtom: wellKnownAtom,
                oldGen: oldGen
            )
        }
    }

    func allocSymbolLocked(
        description: String?,
        isRegistered: Bool = false,
        wellKnownAtom: String? = nil,
        oldGen: Bool = false
    ) throws -> JSValue {
        let symId = nextSymbolId
        nextSymbolId &+= 1
        if nextSymbolId == 0 { nextSymbolId = 1 }

        let atomKey: String
        if let wk = wellKnownAtom {
            atomKey = wk
        } else if isRegistered, let d = description {
            atomKey = "\(JSVM.symPrefix)for_\(d)"
        } else {
            atomKey = "\(JSVM.symPrefix)sym_\(symId)"
        }
        let atomId = internAtom(atomKey)

        let mark = tempRoots.count
        var descIdx: Int? = nil
        if let desc = description {
            let sVal = try allocString(desc, oldGen: oldGen)
            descIdx = pushTempRoot(sVal)
        }
        defer { popTempRoots(to: mark) }
        let symVal = try allocSymbolCell(
            atomId: atomId, aux: isRegistered ? CH_SYMBOL_REGISTERED : 0, extra: symId, descriptionRoot: descIdx, oldGen: oldGen
        )
        let isOld = symVal.asPtr.map { !heap.isInNursery($0.raw) } ?? false
        if isOld {
            oldSymbolByAtomId[atomId] = symVal
        } else {
            localSymbolByAtomId[atomId] = symVal
        }
        return symVal
    }

    /// A new symbol cell. The description is the string in the temporary root `descriptionRoot`.
    func allocSymbolCell(atomId: UInt32, aux: UInt32, extra: UInt32, descriptionRoot: Int?, oldGen: Bool) throws -> JSValue {
        syncFromC()
        let ptr = oldGen
            ? try heap.allocOld(bytes: MemoryLayout<ChSymbolCell>.stride, roots: self)
            : try heap.alloc(bytes: MemoryLayout<ChSymbolCell>.stride, roots: self)
        syncToC()

        let descPtr: HeapPtr32 = descriptionRoot.flatMap { tempRoot(at: $0).asPtr } ?? .null
        let isOld = !heap.isInNursery(ptr.raw)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChSymbolCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_SYMBOL),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: UInt16(aux),
            extra: extra
        )
        cell.pointee.atomId = atomId
        cell.pointee.descOff = descPtr.raw
        if !descPtr.isNull {
            heap.writeBarrier(container: ptr.raw, stored: .string(descPtr))
        }
        return .cell(ptr)
    }

    public func symbolFor(_ key: String) throws -> JSValue {
        try withBoundary {
            if let existing = globalSymbolRegistry[UTF8Key(key)] {
                return existing
            }
            let sym = try allocSymbolLocked(description: key, isRegistered: true, oldGen: true)
            globalSymbolRegistry[UTF8Key(key)] = sym
            return sym
        }
    }

    /// Puts `symbol`, the result of Symbol.for(key), in ChVmState.symForCache when `key` is a
    /// string of at most 16 bytes (CH_NATIVE_FAST_SYMBOL_FOR).
    func noteSymbolFor(key: JSValue, symbol: JSValue) {
        guard key.isString else { return }
        var lo: UInt64 = 0, hi: UInt64 = 0, len: UInt32 = 0, cIdx: UInt32 = 0
        guard ch_byval_pack_key16(statePtr.pointee.cageBase, key.raw, &lo, &hi, &len, &cIdx, 0) != 0 else { return }
        withUnsafeMutablePointer(to: &statePtr.pointee.symForCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChSymForEntry.self, capacity: Int(CH_SYMFOR_CACHE_SIZE)) { buf in
                buf[Int(cIdx & (CH_SYMFOR_CACHE_SIZE - 1))] = ChSymForEntry(keyLo: lo, keyHi: hi, keyLen: len, pad: 0, sym: symbol.raw)
            }
        }
    }

    func clearSymbolForCache() {
        withUnsafeMutablePointer(to: &statePtr.pointee.symForCache) { tuplePtr in
            tuplePtr.withMemoryRebound(to: ChSymForEntry.self, capacity: Int(CH_SYMFOR_CACHE_SIZE)) { buf in
                for i in 0..<Int(CH_SYMFOR_CACHE_SIZE) where buf[i].sym != 0 {
                    buf[i] = ChSymForEntry()
                }
            }
        }
    }

    public func symbolKeyFor(_ symVal: JSValue) -> String? {
        withBoundary {
            guard symVal.isCell, let ptr = symVal.asPtr, !ptr.isNull else { return nil }
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_SYMBOL, (hdr.aux & 1) != 0 else { return nil }
            let cell = raw.load(as: ChSymbolCell.self)
            guard cell.descOff != 0 else { return "" }
            return readString(.string(HeapPtr32(unchecked: cell.descOff)))
        }
    }

    @inline(__always)
    func lookupSymbolByAtomId(_ atomId: UInt32) -> JSValue? {
        if let v = oldSymbolByAtomId[atomId] { return v }
        return localSymbolByAtomId[atomId]
    }

    func installSymbolBuiltin() throws {
        func unwrapSymbol(_ vm: JSVM, _ val: JSValue, _ methodName: String) throws -> JSValue {
            if vm.isSymbolValue(val) { return val }
            if val.isObject {
                let pv = vm.getProperty(val, atomId: vm.internAtom(JSVM.symPrim))
                if vm.isSymbolValue(pv) { return pv }
            }
            throw VMError.jsException("TypeError: Symbol.prototype.\(methodName) requires that 'this' be a Symbol")
        }

        let symbolCtor = try registerNativeFunction({ vm, _, args in
            if args.isEmpty || args[0].isUndefined {
                return try vm.allocSymbol(description: nil)
            }
            let desc = try vm.toJSString(args[0])
            return try vm.allocSymbol(description: desc)
        }, name: "Symbol", length: 0, isConstructor: true, constructor: { _, _, _ in
            throw VMError.jsException("TypeError: Symbol is not a constructor")
        }, prototype: symbolProto)

        let symProtoVal = JSValue.object(symbolProto)
        try defineBuiltin(symProtoVal, name: "constructor", value: symbolCtor, attrs: .builtinMethod)
        try defineMethod(symProtoVal, "toString", length: 0) { vm, thisVal, _ in
            let sym = try unwrapSymbol(vm, thisVal, "toString")
            let desc = vm.symbolDescription(sym) ?? ""
            return try vm.allocString("Symbol(\(desc))")
        }
        try defineMethod(symProtoVal, "valueOf", length: 0) { vm, thisVal, _ in
            return try unwrapSymbol(vm, thisVal, "valueOf")
        }
        let symToPrimFn = try registerNativeFunction({ vm, thisVal, _ in
            return try unwrapSymbol(vm, thisVal, "[Symbol.toPrimitive]")
        }, name: "[Symbol.toPrimitive]", length: 1)
        try defineBuiltin(symProtoVal, name: JSVM.symToPrimitive, value: symToPrimFn, attrs: [.configurable])
        try defineBuiltin(symProtoVal, name: JSVM.symToStringTag, value: try allocString("Symbol", oldGen: true), attrs: .builtinMeta)
        let symDescGetterFn: NativeFunction = { vm, thisVal, _ in
            let sym = try unwrapSymbol(vm, thisVal, "description")
            guard let desc = vm.symbolDescription(sym) else { return .undefined }
            return try vm.allocString(desc)
        }
        let symDescGetterVal = try registerNativeFunction(symDescGetterFn, name: "get description", length: 0)
        try defineAccessor(on: symbolProto, name: "description", getter: symDescGetterFn, setter: nil, getterValue: symDescGetterVal, attrs: [.configurable])

        try defineMethod(symbolCtor, "for", length: 1) { vm, _, args in
            let key = args.isEmpty ? "undefined" : try vm.toJSString(args[0])
            let mark = vm.pushTempRoot(args.isEmpty ? .undefined : args[0])
            defer { vm.popTempRoots(to: mark) }
            let sym = try vm.symbolFor(key)
            vm.noteSymbolFor(key: vm.tempRoot(at: mark), symbol: sym)
            return sym
        }
        setNativeFastKind(getProperty(symbolCtor, atomId: internAtom("for")), CH_NATIVE_FAST_SYMBOL_FOR)
        try defineMethod(symbolCtor, "keyFor", length: 1) { vm, _, args in
            guard let first = args.first, vm.isSymbolValue(first) else {
                throw VMError.jsException("TypeError: Symbol.keyFor requires a symbol argument")
            }
            guard let key = vm.symbolKeyFor(first) else { return .undefined }
            return try vm.allocString(key)
        }

        let wellKnownPairs: [(String, String)] = [
            ("toStringTag", JSVM.symToStringTag),
            ("iterator", JSVM.symIterator),
            ("toPrimitive", JSVM.symToPrimitive),
            ("asyncIterator", "\(JSVM.symPrefix)asyncIterator"),
            ("hasInstance", "\(JSVM.symPrefix)hasInstance"),
            ("isConcatSpreadable", "\(JSVM.symPrefix)isConcatSpreadable"),
            ("match", "\(JSVM.symPrefix)match"),
            ("matchAll", "\(JSVM.symPrefix)matchAll"),
            ("replace", "\(JSVM.symPrefix)replace"),
            ("search", "\(JSVM.symPrefix)search"),
            ("species", "\(JSVM.symPrefix)species"),
            ("split", "\(JSVM.symPrefix)split"),
            ("unscopables", "\(JSVM.symPrefix)unscopables"),
            ("dispose", "\(JSVM.symPrefix)dispose"),
            ("asyncDispose", "\(JSVM.symPrefix)asyncDispose"),
        ]
        for (propName, atomKey) in wellKnownPairs {
            let sym: JSValue
            if let existing = wellKnownSymbols[propName] {
                sym = existing
            } else {
                sym = try allocSymbolLocked(
                    description: "Symbol.\(propName)",
                    isRegistered: false,
                    wellKnownAtom: atomKey,
                    oldGen: true
                )
                wellKnownSymbols[propName] = sym
            }
            try defineBuiltin(symbolCtor, name: propName, value: sym, attrs: .builtinConst)
        }
        try defineBuiltin(.object(globalObject), name: "Symbol", value: symbolCtor, attrs: .builtinMethod)
    }

    // MARK: - Arbitrary-Precision BigInt (CH_CELL_BIGINT, backed by BigInt.c)

    public func allocBigInt(int64 value: Int64) throws -> JSValue {
        try withBoundary {
            if value == 0 {
                return try allocBigIntRaw(isNegative: false, limbs: nil, count: 0)
            }
            var mag: UInt64 = value < 0
                ? (value == Int64.min ? (UInt64(1) << 63) : UInt64(-value))
                : UInt64(value)
            return try withUnsafePointer(to: &mag) { ptr in
                try allocBigIntRaw(isNegative: value < 0, limbs: ptr, count: 1)
            }
        }
    }

    public func allocBigInt(uint64 value: UInt64) throws -> JSValue {
        try withBoundary {
            if value == 0 {
                return try allocBigIntRaw(isNegative: false, limbs: nil, count: 0)
            }
            var v = value
            return try withUnsafePointer(to: &v) { ptr in
                try allocBigIntRaw(isNegative: false, limbs: ptr, count: 1)
            }
        }
    }

    func allocBigIntRaw(isNegative: Bool, limbs: UnsafePointer<UInt64>?, count: Int) throws -> JSValue {
        var n = count
        if let limbs {
            while n > 0 && limbs[n - 1] == 0 { n -= 1 }
        } else {
            n = 0
        }
        let neg = isNegative && n > 0
        let bytes = MemoryLayout<ChBigIntCell>.stride + n * 8
        syncFromC()
        let ptr = try heap.alloc(bytes: bytes, roots: self)
        syncToC()

        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cell = raw.assumingMemoryBound(to: ChBigIntCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_BIGINT),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: neg ? 1 : 0,
            extra: UInt32(n)
        )
        if n > 0, let limbs {
            memcpy(raw.advanced(by: MemoryLayout<ChBigIntCell>.stride), limbs, n * 8)
        }
        return .cell(ptr)
    }

    func allocBigIntBuf(_ buf: UnsafePointer<ChBigIntBuf>) throws -> JSValue {
        try allocBigIntRaw(
            isNegative: buf.pointee.isNeg != 0,
            limbs: buf.pointee.limbs,
            count: Int(buf.pointee.count)
        )
    }

    func allocBigIntCopy(from source: JSVM, _ val: JSValue) throws -> JSValue {
        guard val.isCell, let ptr = val.asPtr, !ptr.isNull else {
            throw VMError.foreignValue("Cell value cannot be cloned across runtimes")
        }
        let raw = source.heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_BIGINT else {
            throw VMError.foreignValue("Cell value cannot be cloned across runtimes")
        }
        let count = Int(hdr.extra)
        if count == 0 { return try allocBigIntRaw(isNegative: false, limbs: nil, count: 0) }
        var copy = [UInt64](repeating: 0, count: count)
        memcpy(&copy, raw.advanced(by: MemoryLayout<ChBigIntCell>.stride), count * 8)
        return try copy.withUnsafeBufferPointer { buf in
            try allocBigIntRaw(isNegative: (hdr.aux & 1) != 0, limbs: buf.baseAddress, count: count)
        }
    }

    public func bigIntIsInt64(_ val: JSValue) -> Bool {
        withBoundary { bigIntToInt64(val) != nil }
    }

    public func bigIntIsUInt64(_ val: JSValue) -> Bool {
        withBoundary { bigIntToUInt64(val) != nil }
    }

    public func bigIntToInt64(_ val: JSValue) -> Int64? {
        withBoundary {
            var out: Int64 = 0
            return ch_bigint_to_int64(statePtr.pointee.cageBase, val.raw, &out) != 0 ? out : nil
        }
    }

    public func bigIntToUInt64(_ val: JSValue) -> UInt64? {
        withBoundary {
            var out: UInt64 = 0
            return ch_bigint_to_uint64(statePtr.pointee.cageBase, val.raw, &out) != 0 ? out : nil
        }
    }

    public func bigIntToUInt64Truncating(_ val: JSValue) -> UInt64 {
        withBoundary {
            ch_bigint_to_uint64_trunc(statePtr.pointee.cageBase, val.raw)
        }
    }

    public func bigIntToInt64Truncating(_ val: JSValue) -> Int64 {
        Int64(bitPattern: bigIntToUInt64Truncating(val))
    }

    public func bigIntEquals(_ a: JSValue, _ b: JSValue) -> Bool {
        withBoundary {
            ch_bigint_equals(statePtr.pointee.cageBase, a.raw, b.raw) != 0
        }
    }

    private func throwBigIntStatus(_ st: ChBigIntStatus, op: UInt32 = 0) throws -> Never {
        switch st {
        case CH_BI_ERR_DIV_ZERO:
            throw VMError.jsException("RangeError: Division by zero")
        case CH_BI_ERR_RANGE:
            throw VMError.jsException("RangeError: Maximum BigInt size exceeded")
        case CH_BI_ERR_OOM:
            throw VMError.outOfMemory
        default:
            if op == UInt32(CH_OP_USHR.rawValue) {
                throw VMError.jsException("TypeError: BigInts have no unsigned right shift, use >> instead")
            }
            throw VMError.jsException("TypeError: Cannot mix BigInt and other types, use explicit conversions")
        }
    }

    func bigIntBinaryOp(op: UInt32, lhs: JSValue, rhs: JSValue) throws -> JSValue {
        let mark = tempRoots.count
        let lIdx = pushTempRoot(lhs)
        let rIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }

        if op == UInt32(CH_OP_NEG.rawValue) || op == UInt32(CH_OP_BIT_NOT.rawValue) ||
           op == UInt32(CH_OP_MOVE.rawValue) ||
           op == UInt32(CH_OP_INC_REG.rawValue) || op == UInt32(CH_OP_DEC_REG.rawValue) {
            var v = tempRoot(at: lIdx)
            if v.isObject || v.isClosure {
                v = try toPrimitiveThrowing(v, hint: .number)
                tempRoots[lIdx] = v
            }
            if op == UInt32(CH_OP_MOVE.rawValue) {
                return isBigIntValue(v) ? v : .number(try toNumberThrowing(v))
            }
            if !isBigIntValue(v) {
                let n = try toNumberThrowing(v)
                switch op {
                case UInt32(CH_OP_NEG.rawValue): return .number(-n)
                case UInt32(CH_OP_BIT_NOT.rawValue): return .number(Double(~ch_f64_to_i32(n)))
                case UInt32(CH_OP_INC_REG.rawValue): return .number(n + 1.0)
                default: return .number(n - 1.0)
                }
            }
            var out = ChBigIntBuf()
            ch_bigint_buf_init(&out)
            defer { ch_bigint_buf_free(&out) }
            let st = ch_bigint_unary_op_buf(statePtr.pointee.cageBase, op, v.raw, &out)
            if st != CH_BI_OK { try throwBigIntStatus(st, op: op) }
            return try allocBigIntBuf(&out)
        }

        // Binary ops: ES ApplyStringOrNumericBinaryOperator evaluates ToNumeric(lhs) BEFORE ToNumeric(rhs)
        var lv = tempRoot(at: lIdx)
        if lv.isObject || lv.isClosure {
            lv = try toPrimitiveThrowing(lv, hint: .number)
            tempRoots[lIdx] = lv
        }
        let lIsBI = isBigIntValue(lv)
        var ln: Double = 0.0
        if !lIsBI {
            ln = try toNumberThrowing(lv)
        }
        var rv = tempRoot(at: rIdx)
        if rv.isObject || rv.isClosure {
            rv = try toPrimitiveThrowing(rv, hint: .number)
            tempRoots[rIdx] = rv
        }
        lv = tempRoot(at: lIdx)
        rv = tempRoot(at: rIdx)

        let rIsBI = isBigIntValue(rv)
        if !lIsBI && !rIsBI {
            let rn = try toNumberThrowing(rv)
            switch op {
            case UInt32(CH_OP_SUB.rawValue): return .number(ln - rn)
            case UInt32(CH_OP_MUL.rawValue): return .number(ln * rn)
            case UInt32(CH_OP_DIV.rawValue): return .number(ln / rn)
            case UInt32(CH_OP_MOD.rawValue): return .number(fmod(ln, rn))
            case UInt32(CH_OP_BIT_AND.rawValue): return .number(Double(ch_f64_to_i32(ln) & ch_f64_to_i32(rn)))
            case UInt32(CH_OP_BIT_OR.rawValue): return .number(Double(ch_f64_to_i32(ln) | ch_f64_to_i32(rn)))
            case UInt32(CH_OP_BIT_XOR.rawValue): return .number(Double(ch_f64_to_i32(ln) ^ ch_f64_to_i32(rn)))
            case UInt32(CH_OP_SHL.rawValue): return .number(Double(Int32(bitPattern: ch_f64_to_u32(ln) &<< (ch_f64_to_u32(rn) & 31))))
            case UInt32(CH_OP_SHR.rawValue): return .number(Double(ch_f64_to_i32(ln) >> (ch_f64_to_u32(rn) & 31)))
            case UInt32(CH_OP_USHR.rawValue): return .number(Double(ch_f64_to_u32(ln) >> (ch_f64_to_u32(rn) & 31)))
            default: return .nan
            }
        }
        if !rIsBI {
            _ = try toNumberThrowing(rv)
        }
        guard lIsBI && rIsBI else {
            throw VMError.jsException("TypeError: Cannot mix BigInt and other types, use explicit conversions")
        }

        var out = ChBigIntBuf()
        ch_bigint_buf_init(&out)
        defer { ch_bigint_buf_free(&out) }
        let st = ch_bigint_binary_op_buf(statePtr.pointee.cageBase, op, lv.raw, rv.raw, &out)
        if st != CH_BI_OK { try throwBigIntStatus(st, op: op) }
        return try allocBigIntBuf(&out)
    }

    func bigIntPow(_ baseVal: JSValue, _ expVal: JSValue) throws -> JSValue {
        var out = ChBigIntBuf()
        ch_bigint_buf_init(&out)
        defer { ch_bigint_buf_free(&out) }
        let st = ch_bigint_pow_buf(statePtr.pointee.cageBase, baseVal.raw, expVal.raw, &out)
        if st != CH_BI_OK {
            if st == CH_BI_ERR_RANGE {
                throw VMError.jsException("RangeError: Exponent must be positive or within BigInt size limit")
            }
            try throwBigIntStatus(st)
        }
        return try allocBigIntBuf(&out)
    }

    func bigIntEqualsNumber(_ biVal: JSValue, _ d: Double) -> Bool {
        ch_bigint_equals_double(statePtr.pointee.cageBase, biVal.raw, d) != 0
    }

    func compareBigInt(_ a: JSValue, _ b: JSValue) -> Int {
        Int(ch_bigint_compare(statePtr.pointee.cageBase, a.raw, b.raw))
    }

    func compareBigIntLessThan(_ lhs: JSValue, _ rhs: JSValue) throws -> Bool? {
        let mark = tempRoots.count
        let lIdx = pushTempRoot(lhs)
        let rIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }

        var a = tempRoot(at: lIdx)
        var b = tempRoot(at: rIdx)
        if a.isString {
            guard let parsed = try? parseBigIntFromStringValue(a) else { return nil }
            tempRoots[lIdx] = parsed
            a = parsed
        }
        if b.isString {
            guard let parsed = try? parseBigIntFromStringValue(b) else { return nil }
            tempRoots[rIdx] = parsed
            b = parsed
        }
        if isBigIntValue(a) && isBigIntValue(b) {
            return ch_bigint_compare(statePtr.pointee.cageBase, a.raw, b.raw) < 0
        }
        if isBigIntValue(a) {
            let nb = try toNumberThrowing(b)
            var cmp: Int32 = 0
            guard ch_bigint_compare_double(statePtr.pointee.cageBase, tempRoot(at: lIdx).raw, nb, &cmp) != 0 else { return nil }
            return cmp < 0
        }
        if isBigIntValue(b) {
            let na = try toNumberThrowing(a)
            var cmp: Int32 = 0
            guard ch_bigint_compare_double(statePtr.pointee.cageBase, tempRoot(at: rIdx).raw, na, &cmp) != 0 else { return nil }
            return cmp > 0
        }
        return nil
    }

    public func bigIntToString(_ val: JSValue, radix: Int = 10) -> String {
        withBoundary {
            withUnsafeTemporaryAllocation(of: CChar.self, capacity: 256) { stackBuf in
                var heapBuf: UnsafeMutablePointer<CChar>? = nil
                var outLen: Int = 0
                guard let ptr = ch_bigint_to_string(
                    statePtr.pointee.cageBase, val.raw, Int32(radix),
                    stackBuf.baseAddress, stackBuf.count, &heapBuf, &outLen
                ) else { return "0" }
                defer { if let h = heapBuf { free(h) } }
                return ptr.withMemoryRebound(to: UInt8.self, capacity: outLen) { u8 in
                    String(decoding: UnsafeBufferPointer(start: u8, count: outLen), as: UTF8.self)
                }
            }
        }
    }

    func allocBigIntString(_ val: JSValue, radix: Int = 10) throws -> JSValue {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: 256) { stackBuf in
            var heapBuf: UnsafeMutablePointer<CChar>? = nil
            var outLen: Int = 0
            guard let ptr = ch_bigint_to_string(
                statePtr.pointee.cageBase, val.raw, Int32(radix),
                stackBuf.baseAddress, stackBuf.count, &heapBuf, &outLen
            ) else { throw VMError.outOfMemory }
            defer { if let h = heapBuf { free(h) } }
            return try ptr.withMemoryRebound(to: UInt8.self, capacity: outLen) { u8 in
                try allocStringInline(bytes: UnsafeBufferPointer(start: u8, count: outLen))
            }
        }
    }

    func parseBigIntFromStringValue(_ strVal: JSValue) throws -> JSValue {
        guard let bytes = readStringBytes(strVal) else {
            return try allocBigIntRaw(isNegative: false, limbs: nil, count: 0)
        }
        var out = ChBigIntBuf()
        ch_bigint_buf_init(&out)
        defer { ch_bigint_buf_free(&out) }
        let st = ch_bigint_parse_bytes_buf(bytes.baseAddress, bytes.count, &out)
        if st != CH_BI_OK {
            if st == CH_BI_ERR_OOM { throw VMError.outOfMemory }
            throw VMError.jsException("SyntaxError: Cannot convert \(readString(strVal) ?? "") to a BigInt")
        }
        return try allocBigIntBuf(&out)
    }

    public func parseBigIntFromString(_ raw: String) throws -> JSValue {
        try withBoundary {
            var s = raw
            var out = ChBigIntBuf()
            ch_bigint_buf_init(&out)
            defer { ch_bigint_buf_free(&out) }
            let st = s.withUTF8 { buf in
                ch_bigint_parse_bytes_buf(buf.baseAddress, buf.count, &out)
            }
            if st != CH_BI_OK {
                if st == CH_BI_ERR_OOM { throw VMError.outOfMemory }
                throw VMError.jsException("SyntaxError: Cannot convert \(raw) to a BigInt")
            }
            return try allocBigIntBuf(&out)
        }
    }

    public func toBigIntThrowing(_ val: JSValue) throws -> JSValue {
        if isBigIntValue(val) { return val }
        if val.isUndefined || val.isNull || val.isNumber || isSymbolValue(val) {
            throw VMError.jsException("TypeError: Cannot convert \(toDisplayString(val)) to a BigInt")
        }
        if let b = val.asBool { return try allocBigInt(int64: b ? 1 : 0) }
        if val.isString { return try parseBigIntFromStringValue(val) }
        let prim = try toPrimitiveThrowing(val, hint: .number)
        return try toBigIntThrowing(prim)
    }

    func installBigIntBuiltin() throws {
        func allocFromDouble(_ vm: JSVM, _ n: Double, errMsg: String) throws -> JSValue {
            var out = ChBigIntBuf()
            ch_bigint_buf_init(&out)
            defer { ch_bigint_buf_free(&out) }
            let st = ch_bigint_from_double_buf(n, &out)
            if st != CH_BI_OK {
                if st == CH_BI_ERR_OOM { throw VMError.outOfMemory }
                throw VMError.jsException(errMsg)
            }
            return try vm.allocBigIntBuf(&out)
        }

        let bigIntCtor = try registerNativeFunction({ vm, _, args in
            let arg = args.isEmpty ? .undefined : args[0]
            if vm.isBigIntValue(arg) { return arg }
            if let n = arg.asNumber {
                return try allocFromDouble(vm, n, errMsg: "RangeError: The number \(vm.toDisplayString(arg)) cannot be converted to a BigInt because it is not an integer")
            }
            if let b = arg.asBool { return try vm.allocBigInt(int64: b ? 1 : 0) }
            if arg.isString { return try vm.parseBigIntFromStringValue(arg) }
            if arg.isObject || arg.isClosure {
                let prim = try vm.toPrimitiveThrowing(arg, hint: .number)
                if let n = prim.asNumber {
                    return try allocFromDouble(vm, n, errMsg: "RangeError: Cannot convert non-integer number to BigInt")
                }
                return try vm.toBigIntThrowing(prim)
            }
            throw VMError.jsException("TypeError: Cannot convert \(vm.toDisplayString(arg)) to a BigInt")
        }, name: "BigInt", length: 1, isConstructor: true, constructor: { _, _, _ in
            throw VMError.jsException("TypeError: BigInt is not a constructor")
        }, prototype: bigintProto)

        func toBigIntBitsIndex(_ vm: JSVM, _ arg: JSValue) throws -> UInt64 {
            if arg.isUndefined { return 0 }
            let n = try vm.toNumberThrowing(arg)
            let intN = n.isNaN ? 0.0 : trunc(n)
            if !intN.isFinite || intN < 0.0 || intN > 9_007_199_254_740_991.0 {
                throw VMError.jsException("RangeError: Invalid bits value")
            }
            return UInt64(intN)
        }

        func runBigIntAsN(_ vm: JSVM, args: UnsafeBufferPointer<JSValue>, signed: Int32) throws -> JSValue {
            let mark = vm.tempRoots.count
            let biArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let bitsU64 = try toBigIntBitsIndex(vm, args.count > 0 ? args[0] : .undefined)
            let bi = try vm.toBigIntThrowing(biArgIdx >= 0 ? vm.tempRoot(at: biArgIdx) : .undefined)
            if bitsU64 == 0 { return try vm.allocBigInt(int64: 0) }
            var out = ChBigIntBuf()
            ch_bigint_buf_init(&out)
            defer { ch_bigint_buf_free(&out) }
            let st = ch_bigint_as_int_n_buf(vm.statePtr.pointee.cageBase, bi.raw, bitsU64, signed, &out)
            if st != CH_BI_OK {
                if st == CH_BI_ERR_RANGE { throw VMError.jsException("RangeError: BigInt size exceeds implementation limit") }
                try vm.throwBigIntStatus(st)
            }
            return try vm.allocBigIntBuf(&out)
        }

        try defineMethod(bigIntCtor, "asUintN", length: 2) { vm, _, args in
            try runBigIntAsN(vm, args: args, signed: 0)
        }
        try defineMethod(bigIntCtor, "asIntN", length: 2) { vm, _, args in
            try runBigIntAsN(vm, args: args, signed: 1)
        }

        func unwrapBigInt(_ vm: JSVM, _ thisVal: JSValue, _ methodName: String) throws -> JSValue {
            if vm.isBigIntValue(thisVal) { return thisVal }
            if thisVal.isObject && vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                if vm.isBigIntValue(pv) { return pv }
            }
            throw VMError.jsException("TypeError: BigInt.prototype.\(methodName) requires a BigInt")
        }

        let biProtoVal = JSValue.object(bigintProto)
        try defineBuiltin(biProtoVal, name: "constructor", value: bigIntCtor, attrs: .builtinMethod)
        try defineBuiltin(biProtoVal, name: JSVM.symToStringTag, value: try allocString("BigInt", oldGen: true), attrs: .builtinMeta)
        try defineMethod(biProtoVal, "valueOf", length: 0) { vm, thisVal, _ in
            try unwrapBigInt(vm, thisVal, "valueOf")
        }
        try defineMethod(biProtoVal, "toString", length: 0) { vm, thisVal, args in
            let bi = try unwrapBigInt(vm, thisVal, "toString")
            let mark = vm.pushTempRoot(bi)
            defer { vm.popTempRoots(to: mark) }
            let radix: Int
            if args.isEmpty || args[0].isUndefined {
                radix = 10
            } else {
                let rd = try vm.toNumberThrowing(args[0])
                radix = rd.isNaN ? 0 : Int(trunc(max(0, min(rd, 100))))
            }
            guard radix >= 2 && radix <= 36 else {
                throw VMError.jsException("RangeError: toString() radix must be between 2 and 36")
            }
            return try vm.allocBigIntString(vm.tempRoot(at: mark), radix: radix)
        }
        try defineMethod(biProtoVal, "toLocaleString", length: 0) { vm, thisVal, args in
            let bi = try unwrapBigInt(vm, thisVal, "toLocaleString")
            let mark = vm.pushTempRoot(bi)
            let locIdx = args.count > 0 ? vm.pushTempRoot(args[0]) : -1
            let optIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let locVal = locIdx >= 0 ? vm.tempRoot(at: locIdx) : .undefined
            let optVal = optIdx >= 0 ? vm.tempRoot(at: optIdx) : .undefined
            let formatted = try vm.intlFormatNumber(vm.tempRoot(at: mark), localesVal: locVal, optionsVal: optVal)
            return try vm.allocString(formatted)
        }

        try defineBuiltin(.object(globalObject), name: "BigInt", value: bigIntCtor, attrs: .builtinMethod)
        setNativeFastKind(bigIntCtor, CH_NATIVE_FAST_BIGINT_CTOR)

        // Compiler runtime helpers for BigInt literals and `**`
        try setGlobal("__ch_bigint", try registerNativeFunction { vm, _, args in
            guard let first = args.first, first.isString else {
                return try vm.allocBigInt(int64: 0)
            }
            return try vm.parseBigIntFromStringValue(first)
        })
        try setGlobal("__ch_pow", try registerNativeFunction { vm, _, args in
            let a = args.count > 0 ? args[0] : .undefined
            let b = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(a)
            let bIdx = vm.pushTempRoot(b)
            defer { vm.popTempRoots(to: mark) }
            // ECMA-262: ToNumeric(lhs) must complete (and throw on Symbol) before ToNumeric(rhs)
            var lv = vm.tempRoot(at: mark)
            if lv.isObject || lv.isClosure {
                lv = try vm.toPrimitiveThrowing(lv, hint: .number)
                vm.tempRoots[mark] = lv
            }
            let lIsBigInt = vm.isBigIntValue(lv)
            var x = 0.0
            if !lIsBigInt {
                x = try vm.toNumberThrowing(lv)
                vm.tempRoots[mark] = .number(x)
            }
            var rv = vm.tempRoot(at: bIdx)
            if rv.isObject || rv.isClosure {
                rv = try vm.toPrimitiveThrowing(rv, hint: .number)
                vm.tempRoots[bIdx] = rv
            }
            let rIsBigInt = vm.isBigIntValue(rv)
            var y = 0.0
            if !rIsBigInt {
                y = try vm.toNumberThrowing(rv)
                vm.tempRoots[bIdx] = .number(y)
            }
            lv = vm.tempRoot(at: mark)
            rv = vm.tempRoot(at: bIdx)
            if lIsBigInt || rIsBigInt {
                return try vm.bigIntPow(lv, rv)
            }
            return .number(ch_js_math_pow(x, y))
        })
    }

    // MARK: - Microtask Queue & ES6 Promise

    public func queueMicrotask(_ callback: JSValue, arg0: JSValue = .empty, swallowJSException: Bool = false) {
        queueMicrotaskWithFlags(callback, arg0: arg0, swallowJSException: swallowJSException, flags: 0)
    }

    func queueMicrotaskWithFlags(_ callback: JSValue, arg0: JSValue = .empty, swallowJSException: Bool = false, flags: UInt32) {
        withBoundary {
            appendMicrotaskEntry(ChMicrotaskEntry(
                callback: callback.raw,
                arg0: arg0.raw,
                swallowJSException: swallowJSException ? 1 : 0,
                pad: flags
            ))
        }
    }

    public var hasPendingMicrotasks: Bool {
        withBoundary { statePtr.pointee.microtaskHead < statePtr.pointee.microtaskTail }
    }

    /// Drain queued microtasks in FIFO order.
    /// `maxTasks < 0` drains until empty; `maxTasks >= 0` runs at most `maxTasks` jobs.
    /// Returns `true` if the queue is empty after draining.
    @discardableResult
    public func drainMicrotasks(maxTasks: Int = -1) throws -> Bool {
        try withBoundary {
            var executed = 0
            while statePtr.pointee.microtaskHead < statePtr.pointee.microtaskTail {
                if maxTasks >= 0 && executed >= maxTasks {
                    return false
                }
                // Fast path: drain consecutive closure microtasks entirely in C without FFI crossings.
                if statePtr.pointee.hasFuelLimit == 0 && statePtr.pointee.hostCallFastEnabled != 0 && statePtr.pointee.debugFlags == 0 {
                    let rem: Int32 = maxTasks >= 0 ? Int32(min(maxTasks - executed, Int(Int32.max))) : -1
                    var cExec: Int32 = 0
                    var fallbackEntry = ChMicrotaskEntry(callback: CH_ETAG_EMPTY, arg0: CH_ETAG_EMPTY, swallowJSException: 0, pad: 0)
                    syncToC()
                    let cStatus = chamois_drain_c_microtasks(statePtr, rem, &cExec, &fallbackEntry)
                    syncFromC()
                    executed += Int(cExec)
                    // The caller reads the thrown value from `ChVmState.exception`, as after `callLocked`.
                    if cStatus == CH_DISPATCH_THROW { throw dispatchFailure(cStatus) }
                    if cStatus == CH_DISPATCH_OOM || cStatus == CH_DISPATCH_BUDGET {
                        let error: VMError = cStatus == CH_DISPATCH_OOM ? .outOfMemory : .outOfFuel
                        guard fallbackEntry.callback != CH_ETAG_EMPTY else { throw error }
                        // The handler of a reaction failed: reject its derived promise, as callPreservingException does.
                        let mark = pushTempRoot(JSValue(raw: fallbackEntry.callback))
                        defer { popTempRoots(to: mark) }
                        let reason = (try? makeError(name: "Error", message: String(describing: error))) ?? .undefined
                        fallbackEntry.callback = tempRoot(at: mark).raw
                        fallbackEntry.arg0 = reason.raw
                    }
                    if cStatus != CH_DISPATCH_OK {
                        executed += 1
                        try runMicrotask(fallbackEntry)
                        continue
                    }
                    if maxTasks >= 0 && executed >= maxTasks {
                        return statePtr.pointee.microtaskHead >= statePtr.pointee.microtaskTail
                    }
                    if statePtr.pointee.microtaskHead >= statePtr.pointee.microtaskTail {
                        break
                    }
                }
                guard let mBuf = statePtr.pointee.microtasks else { break }
                let headIdx = Int(statePtr.pointee.microtaskHead)
                let entry = mBuf[headIdx]
                mBuf[headIdx] = ChMicrotaskEntry(callback: CH_ETAG_EMPTY, arg0: CH_ETAG_EMPTY, swallowJSException: 0, pad: 0)
                statePtr.pointee.microtaskHead = UInt32(headIdx &+ 1)
                if statePtr.pointee.microtaskHead == statePtr.pointee.microtaskTail {
                    statePtr.pointee.microtaskHead = 0
                    statePtr.pointee.microtaskTail = 0
                } else if statePtr.pointee.microtaskHead >= 256 {
                    let live = statePtr.pointee.microtaskTail &- statePtr.pointee.microtaskHead
                    memmove(mBuf, mBuf.advanced(by: Int(statePtr.pointee.microtaskHead)), Int(live) * MemoryLayout<ChMicrotaskEntry>.stride)
                    statePtr.pointee.microtaskHead = 0
                    statePtr.pointee.microtaskTail = live
                }
                executed += 1
                try runMicrotask(entry)
            }
            return true
        }
    }

    /// Runs one microtask that is not in the queue now.
    // @ref LLP 0007#promise-jobs -- the C loops run the same entries
    private func runMicrotask(_ entry: ChMicrotaskEntry) throws {
        let mark = tempRoots.count
        let cbIdx = pushTempRoot(JSValue(raw: entry.callback))
        let argVal = JSValue(raw: entry.arg0)
        let argIdx = argVal.isEmpty ? -1 : pushTempRoot(argVal)
        defer { popTempRoots(to: mark) }
        let hasFlag1 = (entry.pad & CH_MICROTASK_FLAG_ARG1_TRUE) != 0
        do {
            if (entry.pad & CH_MICROTASK_PROMISE_JOB) != 0 {
                let state = hasFlag1 ? 2 : 1
                let arg = argIdx >= 0 ? tempRoot(at: argIdx) : .undefined
                if (entry.pad & CH_MICROTASK_FLAG_RESOLVE_PROMISE) != 0 {
                    try settlePromiseHook?(self, tempRoot(at: cbIdx), state, arg)
                } else if (entry.pad & CH_MICROTASK_FLAG_ADOPT) != 0 {
                    try adoptPromiseHook?(self, tempRoot(at: cbIdx), arg)
                } else {
                    try runReactionHook?(self, tempRoot(at: cbIdx), state, arg)
                }
            } else if argIdx >= 0 {
                if hasFlag1 {
                    let args2: (JSValue, JSValue) = (tempRoot(at: argIdx), .bool(true))
                    _ = try withUnsafeBytes(of: args2) { raw in
                        let buf = raw.bindMemory(to: JSValue.self)
                        return try callLocked(tempRoot(at: cbIdx), thisVal: .undefined, args: buf)
                    }
                } else {
                    var a0 = tempRoot(at: argIdx)
                    _ = try withUnsafePointer(to: &a0) { ptr in
                        try callLocked(tempRoot(at: cbIdx), thisVal: .undefined, args: UnsafeBufferPointer(start: ptr, count: 1))
                    }
                }
            } else {
                _ = try callLocked(tempRoot(at: cbIdx), thisVal: .undefined, args: UnsafeBufferPointer(start: nil, count: 0))
            }
        } catch VMError.jsException(let msg) {
            guard entry.swallowJSException != 0 else { throw VMError.jsException(msg) }
            hasPendingJSException = false
            statePtr.pointee.exception = CH_ETAG_UNDEFINED
        }
    }

    // MARK: - JSI HostObject (CH_CELL_JSI_HOST_OBJ)

    public func allocJsiHostObject(
        context: UnsafeMutableRawPointer,
        get: @escaping JsiHostObjectGetFn,
        set: @escaping JsiHostObjectSetFn,
        keys: @escaping JsiHostObjectKeysFn,
        release: @escaping JsiHostObjectReleaseFn,
        proto: HeapPtr32? = nil
    ) throws -> JSValue {
        try withBoundary {
            let entry = JsiHostObjectEntry(context: context, get: get, set: set, keys: keys, release: release)
            let id: UInt32
            if let recycled = freeJsiHostObjectIds.popLast() {
                id = recycled
                jsiHostObjects[Int(id)] = entry
            } else {
                id = UInt32(jsiHostObjects.count)
                jsiHostObjects.append(entry)
            }
            setJsiHostObjCtx(id: id, ctx: context)
            let actualProto = proto ?? objectProto
            let mark = pushTempRoot(actualProto.isNull ? .undefined : .object(actualProto))
            defer { popTempRoots(to: mark) }

            syncFromC()
            let ptr = try heap.alloc(bytes: MemoryLayout<ChJsiHostObjectCell>.stride, roots: self)
            syncToC()

            let resolvedProto = tempRoot(at: mark).asPtr ?? .null
            let isOld = !heap.isInNursery(ptr.raw)
            let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChJsiHostObjectCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_JSI_HOST_OBJ),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: id
            )
            cell.pointee.proto = resolvedProto.raw
            cell.pointee.pad = 0
            if !resolvedProto.isNull {
                heap.writeBarrier(container: ptr.raw, stored: .object(resolvedProto))
            }
            heap.registerFinalizer(ptr)
            return .object(ptr)
        }
    }

    @inline(__always)
    public func isJsiHostObject(_ val: JSValue) -> Bool {
        withBoundary { ch_jsi_is_host_object(statePtr, val.raw) != 0 }
    }

    public func getJsiHostObjectContext(_ val: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            let idx = Int(ch_jsi_host_object_id(statePtr, val.raw))
            guard idx > 0 && idx < jsiHostObjects.count else { return nil }
            return jsiHostObjects[idx]?.context
        }
    }

    func jsiHostObjectGet(_ objVal: JSValue, atomId: UInt32) throws -> JSValue {
        guard let ptr = objVal.asPtr, !ptr.isNull else { return .undefined }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let idx = Int(hdr.extra)
        guard idx > 0 && idx < jsiHostObjects.count, let entry = jsiHostObjects[idx] else {
            return .undefined
        }
        let mark = pushTempRoot(objVal)
        defer { popTempRoots(to: mark) }
        var outRaw: UInt64 = CH_ETAG_UNDEFINED
        syncToC()
        let status = entry.get(statePtr, entry.context, atomId, &outRaw)
        syncFromC()
        if status != CH_DISPATCH_OK {
            if status == CH_DISPATCH_OOM { throw VMError.outOfMemory }
            hasPendingJSException = true
            throw VMError.jsException(safeExceptionSummary(JSValue(raw: statePtr.pointee.exception)))
        }
        let val = JSValue(raw: outRaw)
        if !val.isUndefined {
            return val
        }
        // Check prototype chain if HostObject returned undefined for inherited methods like toString/valueOf
        let curPtr = tempRoot(at: mark).asPtr!
        let protoOff = heap.rawPtr(curPtr).load(as: ChJsiHostObjectCell.self).proto
        if protoOff != 0 {
            let propName = atomName(atomId)
            // Only fall back to prototype for standard Object.prototype / custom prototype properties when defined on proto
            let protoVal = try lookupPropertyWithReceiver(on: .object(HeapPtr32(unchecked: protoOff)), receiver: tempRoot(at: mark), atomId: atomId)
            _ = propName
            if !protoVal.isUndefined {
                return protoVal
            }
        }
        return .undefined
    }

    func jsiHostObjectSet(_ objVal: JSValue, atomId: UInt32, value: JSValue) throws {
        guard let ptr = objVal.asPtr, !ptr.isNull else { return }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let idx = Int(hdr.extra)
        guard idx > 0 && idx < jsiHostObjects.count, let entry = jsiHostObjects[idx] else { return }
        let mark = pushTempRoot(objVal)
        let valIdx = pushTempRoot(value)
        defer { popTempRoots(to: mark) }
        syncToC()
        let status = entry.set(statePtr, entry.context, atomId, tempRoot(at: valIdx).raw)
        syncFromC()
        if status != CH_DISPATCH_OK {
            if status == CH_DISPATCH_OOM { throw VMError.outOfMemory }
            hasPendingJSException = true
            throw VMError.jsException(safeExceptionSummary(JSValue(raw: statePtr.pointee.exception)))
        }
    }

    func jsiHostObjectKeysArray(_ objVal: JSValue) throws -> JSValue {
        guard let ptr = objVal.asPtr, !ptr.isNull else {
            return try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        let idx = Int(hdr.extra)
        guard idx > 0 && idx < jsiHostObjects.count, let entry = jsiHostObjects[idx] else {
            return try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
        }
        let mark = pushTempRoot(objVal)
        defer { popTempRoots(to: mark) }
        var outRaw: UInt64 = CH_ETAG_UNDEFINED
        syncToC()
        let status = entry.keys(statePtr, entry.context, &outRaw)
        syncFromC()
        if status != CH_DISPATCH_OK {
            if status == CH_DISPATCH_OOM { throw VMError.outOfMemory }
            hasPendingJSException = true
            throw VMError.jsException(safeExceptionSummary(JSValue(raw: statePtr.pointee.exception)))
        }
        let arr = JSValue(raw: outRaw)
        return isArrayValue(arr) ? arr : try allocArray(capacity: 0, elementsKind: UInt16(CH_ELEM_PACKED_SV))
    }

    func jsiHostObjectHas(_ objVal: JSValue, key: String) -> Bool {
        guard let keysArr = try? jsiHostObjectKeysArray(objVal) else { return false }
        let len = getArrayLikeLength(keysArr)
        for i in 0..<len {
            let k = getIndexedElement(keysArr, index: i)
            if let s = readString(k), s == key { return true }
            if let symAtom = symbolAtomId(k), atomName(symAtom) == key { return true }
        }
        return false
    }

    // MARK: - NativeState (CH_FLAG_NATIVE_STATE + CH_CELL_NATIVE_STATE)

    private func resolveNativeStateContainer(_ objVal: JSValue, createIfNeeded: Bool) throws -> HeapPtr32? {
        if objVal.isClosure, let ptr = objVal.asPtr, !ptr.isNull {
            let cl = heap.rawPtr(ptr).load(as: ChClosureCell.self)
            if cl.pad != 0 { return HeapPtr32(unchecked: cl.pad) }
            return createIfNeeded ? try ensureClosureProps(objVal) : nil
        }
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return nil }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            return ptr
        case CH_CELL_NATIVE_FN:
            let nf = heap.rawPtr(ptr).load(as: ChNativeFnCell.self)
            if nf.hostId != 0 { return HeapPtr32(unchecked: nf.hostId) }
            return createIfNeeded ? try ensureNativeFnProps(objVal) : nil
        case CH_CELL_HOST_OBJECT:
            return createIfNeeded ? try ensureHostObjectHolder(objVal) : propertyHolder(of: ptr)
        default:
            return nil
        }
    }

    public func hasNativeState(_ objVal: JSValue) -> Bool {
        withBoundary { ch_jsi_has_native_state(statePtr, objVal.raw) != 0 }
    }

    public func getNativeStateContext(_ objVal: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            let atom = internAtom(JSVM.nativeStateAtomName)
            let idx = Int(ch_jsi_get_native_state_id(statePtr, objVal.raw, atom))
            guard idx > 0 && idx < nativeStates.count else { return nil }
            return nativeStates[idx]?.context
        }
    }

    public func setNativeState(
        _ objVal: JSValue,
        context: UnsafeMutableRawPointer?,
        release: JsiNativeStateReleaseFn?
    ) throws {
        try withBoundary {
            if objVal.isObject || objVal.isClosure, let ptr = objVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                let k = UInt32(hdr.kind)
                if k == CH_CELL_JSI_HOST_OBJ || k == CH_CELL_PROXY {
                    throw VMError.runtimeError("Cannot set native state on HostObject or Proxy")
                }
                if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                    throw VMError.jsException("TypeError: Cannot modify native state on a frozen object")
                }
            }
            let mark = pushTempRoot(objVal)
            defer { popTempRoots(to: mark) }
            guard let container = try resolveNativeStateContainer(tempRoot(at: mark), createIfNeeded: true) else {
                throw VMError.runtimeError("Cannot set native state on non-object")
            }
            if (heap.rawPtr(container).load(as: ChCellHeader.self).flags & UInt8(CH_FLAG_FROZEN)) != 0 {
                throw VMError.jsException("TypeError: Cannot modify native state on a frozen object")
            }
            let containerIdx = pushTempRoot(.object(container))
            let atom = internAtom(JSVM.nativeStateAtomName)
            let extAtom = internAtom(JSVM.externalMemoryAtomName)

            // Reuse an existing ChNativeStateCell in place (from either @@nativeState or a prior
            // @@extMem pressure-only cell) so attached external memory pressure is preserved and
            // overwritten cells do not linger or double-count in finalizer lists.
            var existingCellPtr: HeapPtr32? = nil
            var existingFromExtMem = false
            do {
                let cPtr = tempRoot(at: containerIdx).asPtr!
                let raw = heap.rawPtr(cPtr)
                let hdr = raw.load(as: ChCellHeader.self)
                if (hdr.flags & UInt8(CH_FLAG_NATIVE_STATE)) != 0,
                   let oldVal = ownSlotValue(cPtr, atomId: atom),
                   oldVal.isObject, let oldPtr = oldVal.asPtr, !oldPtr.isNull {
                    let oldCell = heap.rawPtr(oldPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    if UInt32(oldCell.pointee.header.kind) == CH_CELL_NATIVE_STATE {
                        existingCellPtr = oldPtr
                    }
                }
                if existingCellPtr == nil,
                   let extVal = ownSlotValue(cPtr, atomId: extAtom),
                   extVal.isObject, let extPtr = extVal.asPtr, !extPtr.isNull {
                    let extCell = heap.rawPtr(extPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    if UInt32(extCell.pointee.header.kind) == CH_CELL_NATIVE_STATE {
                        existingCellPtr = extPtr
                        existingFromExtMem = true
                    }
                }
            }

            if let context, let release {
                let entry = NativeStateEntry(context: context, release: release)
                let id: UInt32
                if let recycled = freeNativeStateIds.popLast() {
                    id = recycled
                    nativeStates[Int(id)] = entry
                } else {
                    id = UInt32(nativeStates.count)
                    nativeStates.append(entry)
                }
                if let existingPtr = existingCellPtr {
                    let cell = heap.rawPtr(existingPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    let oldId = cell.pointee.header.extra
                    let hadPressure = (cell.pointee.header.aux & UInt16(CH_NS_AUX_HAS_PRESSURE)) != 0
                    cell.pointee.header.extra = id
                    if !hadPressure && oldId == 0 {
                        heap.adjustExternalMemoryPressure(
                            cellOff: existingPtr.raw,
                            oldTotal: 0,
                            newTotal: HeapCage.implicitNativeObjectBytes,
                            oldExplicit: 0,
                            newExplicit: 0
                        )
                    }
                    if existingFromExtMem {
                        let nsIdx = pushTempRoot(.object(existingPtr))
                        try defineOwnProperty(tempRoot(at: containerIdx), atomId: atom, value: tempRoot(at: nsIdx), attrs: [])
                        try defineOwnProperty(tempRoot(at: containerIdx), atomId: extAtom, value: .undefined, attrs: [])
                    }
                    let idx = Int(oldId)
                    if idx > 0 && idx < nativeStates.count, let oldEntry = nativeStates[idx] {
                        nativeStates[idx] = nil
                        freeNativeStateIds.append(oldId)
                        oldEntry.release(oldEntry.context)
                    }
                } else {
                    syncFromC()
                    let nsPtr = try heap.alloc(bytes: MemoryLayout<ChNativeStateCell>.stride, roots: self)
                    syncToC()
                    let isOld = !heap.isInNursery(nsPtr.raw)
                    let cell = heap.rawPtr(nsPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    cell.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_NATIVE_STATE),
                        flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                        aux: 0,
                        extra: id
                    )
                    cell.pointee.pad0 = 0
                    cell.pointee.pad1 = 0
                    heap.registerFinalizer(nsPtr)

                    let nsIdx = pushTempRoot(.object(nsPtr))
                    try defineOwnProperty(tempRoot(at: containerIdx), atomId: atom, value: tempRoot(at: nsIdx), attrs: [])
                }
            } else {
                // JSI spec: even when reset with nullptr, hasNativeState remains true while getNativeState returns nullptr
                if let existingPtr = existingCellPtr {
                    let cell = heap.rawPtr(existingPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    let oldId = cell.pointee.header.extra
                    let hadPressure = (cell.pointee.header.aux & UInt16(CH_NS_AUX_HAS_PRESSURE)) != 0
                    cell.pointee.header.extra = 0
                    if !hadPressure && oldId != 0 {
                        heap.adjustExternalMemoryPressure(
                            cellOff: existingPtr.raw,
                            oldTotal: HeapCage.implicitNativeObjectBytes,
                            newTotal: 0,
                            oldExplicit: 0,
                            newExplicit: 0
                        )
                    }
                    let idx = Int(oldId)
                    if idx > 0 && idx < nativeStates.count, let oldEntry = nativeStates[idx] {
                        nativeStates[idx] = nil
                        freeNativeStateIds.append(oldId)
                        oldEntry.release(oldEntry.context)
                    }
                    if !hadPressure && !existingFromExtMem {
                        try defineOwnProperty(tempRoot(at: containerIdx), atomId: atom, value: .null, attrs: [])
                    } else if existingFromExtMem {
                        try defineOwnProperty(tempRoot(at: containerIdx), atomId: atom, value: .null, attrs: [])
                    }
                } else {
                    try defineOwnProperty(tempRoot(at: containerIdx), atomId: atom, value: .null, attrs: [])
                }
            }
            let finalContainer = tempRoot(at: containerIdx).asPtr!
            heap.rawPtr(finalContainer).assumingMemoryBound(to: ChCellHeader.self).pointee.flags |= UInt8(CH_FLAG_NATIVE_STATE)
        }
    }

    // MARK: - GC-Collectible JSI HostFunction (CH_FLAG_JSI_HOST_FN)

    @inline(__always)
    func jsiHostFnDisplayName(_ entry: JsiHostFunctionEntry) -> String {
        let base = atomName(entry.nameAtomId)
        switch entry.namePrefix {
        case 1: return "get \(base)"
        case 2: return "set \(base)"
        default: return base
        }
    }

    public func allocJsiHostFunction(
        name: String,
        paramCount: Int,
        context: UnsafeMutableRawPointer,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) throws -> JSValue {
        try withBoundary {
            try allocJsiHostFunctionLocked(
                nameAtomId: internAtom(name),
                paramCount: paramCount,
                context: context,
                call: call,
                release: release
            )
        }
    }

    func allocJsiHostFunctionLocked(
        nameAtomId: UInt32,
        paramCount: Int,
        context: UnsafeMutableRawPointer,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) throws -> JSValue {
        let entry = JsiHostFunctionEntry(
            nameAtomId: nameAtomId,
            paramCount: paramCount,
            context: context,
            call: call,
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
        syncFromC()
        let ptr = try heap.alloc(bytes: MemoryLayout<ChNativeFnCell>.stride, roots: self)
        syncToC()
        let isOld = !heap.isInNursery(ptr.raw)
        let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChNativeFnCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_NATIVE_FN),
            flags: (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0) | UInt8(CH_FLAG_JSI_HOST_FN),
            aux: 0,
            extra: id
        )
        cell.pointee.hostId = 0
        cell.pointee.proto = 0
        heap.registerFinalizer(ptr)
        return .object(ptr)
    }

    @inline(__always)
    public func isJsiHostFunction(_ val: JSValue) -> Bool {
        withBoundary { ch_jsi_is_host_function(statePtr, val.raw) != 0 }
    }

    public func getJsiHostFunctionContext(_ val: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            let idx = Int(ch_jsi_host_function_id(statePtr, val.raw))
            guard idx > 0 && idx < jsiHostFunctions.count else { return nil }
            return jsiHostFunctions[idx]?.context
        }
    }

    func invokeJsiHostFunction(
        id: UInt32,
        thisVal: JSValue,
        args: UnsafeBufferPointer<JSValue>,
        isConstruct: Bool = false
    ) throws -> JSValue {
        let idx = Int(id)
        guard idx > 0 && idx < jsiHostFunctions.count, let entry = jsiHostFunctions[idx] else {
            throw VMError.jsException("TypeError: Invoked finalized HostFunction")
        }
        if !isConstruct && entry.isClassConstructor && !entry.allowCallWithoutNew {
            throw VMError.jsException("TypeError: Class constructor \(jsiHostFnDisplayName(entry)) cannot be invoked without 'new'")
        }
        // Root `thisVal` and all arguments across the C++ callback (which may allocate / trigger GC)
        let mark = tempRoots.count
        let thisIdx = pushTempRoot(thisVal)
        var argRoots: [Int] = []
        argRoots.reserveCapacity(args.count)
        for a in args { argRoots.append(pushTempRoot(a)) }
        defer { popTempRoots(to: mark) }

        var rawArgs: [UInt64] = []
        rawArgs.reserveCapacity(args.count)
        for r in argRoots { rawArgs.append(tempRoot(at: r).raw) }

        var outRaw: UInt64 = CH_ETAG_UNDEFINED
        syncToC()
        let status: Int32 = rawArgs.withUnsafeBufferPointer { buf in
            entry.call(statePtr, entry.context, tempRoot(at: thisIdx).raw, buf.baseAddress, UInt32(buf.count), &outRaw)
        }
        syncFromC()
        if status != CH_DISPATCH_OK {
            if status == CH_DISPATCH_OOM { throw VMError.outOfMemory }
            hasPendingJSException = true
            throw VMError.jsException(safeExceptionSummary(JSValue(raw: statePtr.pointee.exception)))
        }
        return JSValue(raw: outRaw)
    }

    // MARK: - WeakObject (Flat C Generational Table in JsiSupport.c, Zero Strong Rooting)

    public func allocWeakObject(_ objVal: JSValue) -> WeakObjectHandle {
        withBoundary {
            heap.hasActiveWeakRefs = true
            let packed = ch_weak_obj_alloc(statePtr, objVal.raw)
            return WeakObjectHandle(slot: UInt32(truncatingIfNeeded: packed), generation: UInt32(packed >> 32))
        }
    }

    public func lockWeakObject(_ handle: WeakObjectHandle) -> JSValue {
        withBoundary {
            let packed = UInt64(handle.slot) | (UInt64(handle.generation) << 32)
            return JSValue(raw: ch_weak_obj_lock(statePtr, packed))
        }
    }

    public func releaseWeakObject(_ handle: WeakObjectHandle) {
        withBoundary {
            let packed = UInt64(handle.slot) | (UInt64(handle.generation) << 32)
            ch_weak_obj_release(statePtr, packed)
        }
    }

    // MARK: - External MutableBuffer ArrayBuffer & Memory Pressure

    public func allocExternalArrayBuffer(
        data: UnsafeMutablePointer<UInt8>?,
        byteLength: Int,
        owner: UnsafeMutableRawPointer,
        dealloc: @escaping @convention(c) (UnsafeMutableRawPointer) -> Void
    ) throws -> JSValue {
        try withBoundary {
            try ensureTypedArraysInstalled()
            let box = ExternalBufferBox(
                externalPointer: data,
                byteLength: byteLength,
                owner: owner,
                dealloc: dealloc
            )
            syncFromC()
            let extId = try heap.registerExternalBuffer(box, roots: self)
            let ptr = try heap.alloc(bytes: MemoryLayout<ChArrayBufferCell>.stride, roots: self)
            syncToC()
            let isOld = !heap.isInNursery(ptr.raw)
            let cell = heap.rawPtr(ptr).assumingMemoryBound(to: ChArrayBufferCell.self)
            cell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ARRAY_BUFFER),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: UInt32(byteLength)
            )
            cell.pointee.externalId = extId
            cell.pointee.pad = 0
            cell.pointee.data = data
            heap.registerFinalizer(ptr)
            return .object(ptr)
        }
    }

    public func tryGetExternalBufferOwner(_ abVal: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            guard abVal.isObject, let ptr = abVal.asPtr, !ptr.isNull else { return nil }
            let cell = heap.rawPtr(ptr).load(as: ChArrayBufferCell.self)
            guard UInt32(cell.header.kind) == CH_CELL_ARRAY_BUFFER,
                  (cell.header.flags & UInt8(CH_FLAG_DETACHED)) == 0,
                  cell.externalId != 0,
                  let box = heap.externalBufferBox(id: cell.externalId) else {
                return nil
            }
            return box.externalOwner
        }
    }

    public func setExternalMemoryPressure(_ bytes: Int) {
        withBoundary {
            externalMemoryPressureBytes = max(0, bytes)
        }
    }

    /// Associates an advisory external memory byte count with `objVal`. The charge is debited
    /// automatically when `objVal` is swept and counts toward GC scheduling.
    public func setExternalMemoryPressure(on objVal: JSValue, bytes: Int) throws {
        try withBoundary {
            guard objVal.isObject || objVal.isClosure, let ptr0 = objVal.asPtr, !ptr0.isNull else {
                throw VMError.runtimeError("Cannot set external memory on non-object")
            }
            let clamped = min(max(0, bytes), Int.max / 4)
            let hdr0 = heap.rawPtr(ptr0).load(as: ChCellHeader.self)
            let kind0 = UInt32(hdr0.kind)
            if kind0 == CH_CELL_PROXY {
                throw VMError.runtimeError("Cannot set external memory on Proxy")
            }

            var didIncrease = false
            if kind0 == CH_CELL_JSI_HOST_OBJ {
                let cell = heap.rawPtr(ptr0).assumingMemoryBound(to: ChJsiHostObjectCell.self)
                let hadPressure = (cell.pointee.header.aux & UInt16(CH_NS_AUX_HAS_PRESSURE)) != 0
                let oldExplicit = hadPressure ? Int(cell.pointee.pad) : 0
                let oldTotal = hadPressure ? oldExplicit : HeapCage.implicitNativeObjectBytes
                let newExplicit = Int(min(UInt64(clamped), UInt64(UInt32.max)))
                if !hadPressure && newExplicit == 0 { return }
                cell.pointee.header.aux |= UInt16(CH_NS_AUX_HAS_PRESSURE)
                cell.pointee.pad = UInt32(newExplicit)
                heap.adjustExternalMemoryPressure(
                    cellOff: ptr0.raw,
                    oldTotal: oldTotal,
                    newTotal: newExplicit,
                    oldExplicit: oldExplicit,
                    newExplicit: newExplicit
                )
                didIncrease = newExplicit > oldExplicit
            } else {
                let mark = pushTempRoot(objVal)
                defer { popTempRoots(to: mark) }

                let extAtom = internAtom(JSVM.externalMemoryAtomName)
                let nsAtom = internAtom(JSVM.nativeStateAtomName)

                func findPressureCell(in holder: HeapPtr32) -> HeapPtr32? {
                    let hFlags = heap.rawPtr(holder).load(as: ChCellHeader.self).flags
                    if (hFlags & UInt8(CH_FLAG_NATIVE_STATE)) != 0,
                       let nsVal = ownSlotValue(holder, atomId: nsAtom),
                       nsVal.isObject, let p = nsVal.asPtr, !p.isNull,
                       UInt32(heap.rawPtr(p).load(as: ChCellHeader.self).kind) == CH_CELL_NATIVE_STATE {
                        return p
                    }
                    if let extVal = ownSlotValue(holder, atomId: extAtom),
                       extVal.isObject, let p = extVal.asPtr, !p.isNull,
                       UInt32(heap.rawPtr(p).load(as: ChCellHeader.self).kind) == CH_CELL_NATIVE_STATE {
                        return p
                    }
                    return nil
                }

                let existingHolder = propertyHolder(of: ptr0)
                if let holder = existingHolder, let nsPtr = findPressureCell(in: holder) {
                    let cell = heap.rawPtr(nsPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    let hadPressure = (cell.pointee.header.aux & UInt16(CH_NS_AUX_HAS_PRESSURE)) != 0
                    let oldExplicit: Int
                    if hadPressure {
                        let raw64 = UInt64(cell.pointee.pad0) | (UInt64(cell.pointee.pad1) << 32)
                        oldExplicit = Int(min(raw64, UInt64(Int.max / 4)))
                    } else {
                        oldExplicit = 0
                    }
                    let oldTotal = hadPressure
                        ? oldExplicit
                        : (cell.pointee.header.extra != 0 ? HeapCage.implicitNativeObjectBytes : 0)
                    let u64 = UInt64(clamped)
                    cell.pointee.header.aux |= UInt16(CH_NS_AUX_HAS_PRESSURE)
                    cell.pointee.pad0 = UInt32(truncatingIfNeeded: u64)
                    cell.pointee.pad1 = UInt32(truncatingIfNeeded: u64 >> 32)
                    heap.adjustExternalMemoryPressure(
                        cellOff: nsPtr.raw,
                        oldTotal: oldTotal,
                        newTotal: clamped,
                        oldExplicit: oldExplicit,
                        newExplicit: clamped
                    )
                    didIncrease = clamped > oldExplicit
                } else {
                    if clamped == 0 { return }
                    let holder = try ensurePropertyHolder(tempRoot(at: mark))
                    let holderIdx = pushTempRoot(.object(holder))
                    syncFromC()
                    let nsPtr = try heap.alloc(bytes: MemoryLayout<ChNativeStateCell>.stride, roots: self)
                    syncToC()
                    let isOld = !heap.isInNursery(nsPtr.raw)
                    let u64 = UInt64(clamped)
                    let cell = heap.rawPtr(nsPtr).assumingMemoryBound(to: ChNativeStateCell.self)
                    cell.pointee.header = ChCellHeader(
                        kind: UInt8(CH_CELL_NATIVE_STATE),
                        flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                        aux: UInt16(CH_NS_AUX_HAS_PRESSURE),
                        extra: 0
                    )
                    cell.pointee.pad0 = UInt32(truncatingIfNeeded: u64)
                    cell.pointee.pad1 = UInt32(truncatingIfNeeded: u64 >> 32)
                    heap.registerFinalizer(nsPtr)

                    let nsIdx = pushTempRoot(.object(nsPtr))
                    try defineOwnProperty(tempRoot(at: holderIdx), atomId: extAtom, value: tempRoot(at: nsIdx), attrs: [])
                    didIncrease = true
                }
            }

            if didIncrease {
                let stepThreshold = min(heap.nurseryCapacityBytes, 2 * 1024 * 1024)
                let deltaHigh = heap.explicitPressureDeltaSinceGC >= stepThreshold
                let oldTriggerIdle = heap.incrementalPhase == .idle
                    && heap.oldNativePressureBytes >= heap.nextNativeMarkTriggerBytes
                if deltaHigh || oldTriggerIdle {
                    syncFromC()
                    try heap.collectMinor(roots: self)
                    syncToC()
                }
            }
        }
    }

    public func jsiSetExternalMemoryPressure(_ objVal: JSValue, bytes: Int) -> Int32 {
        let (st, _) = jsiCapture {
            try setExternalMemoryPressure(on: objVal, bytes: bytes)
        }
        return st
    }

    // MARK: - Raw Exception Preservation Helpers (for JSI JSError & Promise)

    /// Format an exception summary without invoking any JS getters or allocating on the JS heap.
    func safeExceptionSummary(_ exc: JSValue) -> String {
        let nameAtom = internAtom("name")
        let msgAtom = internAtom("message")
        var outLen: Int = 0
        if let fast = withUnsafeTemporaryAllocation(of: CChar.self, capacity: 256, { buf -> String? in
            guard ch_jsi_safe_exception_summary(statePtr, exc.raw, nameAtom, msgAtom, buf.baseAddress, buf.count, &outLen) != 0 else {
                return nil
            }
            return buf.baseAddress!.withMemoryRebound(to: UInt8.self, capacity: outLen) { u8 in
                String(decoding: UnsafeBufferPointer(start: u8, count: outLen), as: UTF8.self)
            }
        }) {
            return fast
        }
        if let n = exc.asNumber { return Self.ecmaDoubleToString(n) }
        if let s = readString(exc) { return s }
        if isSymbolValue(exc) { return "Symbol(\(symbolDescription(exc) ?? ""))" }
        if isBigIntValue(exc) { return bigIntToString(exc, radix: 10) }
        if exc.isObject, let ptr = exc.asPtr, !ptr.isNull {
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_OBJECT {
                let name = ownSlotValue(ptr, atomId: nameAtom).flatMap { readString($0) } ?? ({ () -> String? in
                    let oc = raw.load(as: ChObjectCell.self)
                    guard oc.proto != 0 else { return nil }
                    let pPtr = HeapPtr32(unchecked: oc.proto)
                    guard UInt32(heap.rawPtr(pPtr).load(as: ChCellHeader.self).kind) == CH_CELL_OBJECT else { return nil }
                    if let nv = ownSlotValue(pPtr, atomId: nameAtom), let ns = readString(nv), !ns.isEmpty { return ns }
                    if let ctorV = ownSlotValue(pPtr, atomId: internAtom("constructor")), ctorV.isClosure, let cp = ctorV.asPtr, !cp.isNull {
                        let rawFnId = heap.rawPtr(cp).load(as: ChCellHeader.self).extra
                        if let (mod, localId) = resolveFunctionOrigin(rawFnId), localId >= 0 && localId < mod.functionCount {
                            let fnName = mod.functionName(localId: localId)
                            if !fnName.isEmpty && fnName != "<anonymous>" { return fnName }
                        }
                    }
                    return nil
                })()
                let msg = ownSlotValue(ptr, atomId: msgAtom).flatMap { readString($0) }
                if let name, !name.isEmpty {
                    if let msg, !msg.isEmpty { return "\(name): \(msg)" }
                    return name
                }
                if let msg { return msg }
            }
            return "[object Object]"
        }
        return ""
    }

    public func throwRawJSValue(_ val: JSValue) throws -> Never {
        statePtr.pointee.exception = val.raw
        hasPendingJSException = true
        throw VMError.jsException(safeExceptionSummary(val))
    }

    public func callPreservingException(_ callee: JSValue, thisVal: JSValue, args: [JSValue]) -> (ok: Bool, result: JSValue) {
        withBoundary {
            hasPendingJSException = false
            do {
                let res = try call(callee, thisVal: thisVal, args: args)
                return (true, res)
            } catch VMError.jsException(let msg) {
                if hasPendingJSException {
                    hasPendingJSException = false
                    return (false, JSValue(raw: statePtr.pointee.exception))
                }
                let err = (try? makeErrorFromExceptionMessage(msg)) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            } catch {
                let err = (try? makeError(name: "Error", message: String(describing: error))) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            }
        }
    }

    public func constructPreservingException(_ callee: JSValue, args: [JSValue]) -> (ok: Bool, result: JSValue) {
        withBoundary {
            hasPendingJSException = false
            do {
                let res = try args.withUnsafeBufferPointer { buf in
                    try constructValue(callee, args: buf)
                }
                return (true, res)
            } catch VMError.jsException(let msg) {
                if hasPendingJSException {
                    hasPendingJSException = false
                    return (false, JSValue(raw: statePtr.pointee.exception))
                }
                let err = (try? makeErrorFromExceptionMessage(msg)) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            } catch {
                let err = (try? makeError(name: "Error", message: String(describing: error))) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            }
        }
    }

    public func getPropertyPreservingException(_ objVal: JSValue, atomId: UInt32) -> (ok: Bool, result: JSValue) {
        withBoundary {
            hasPendingJSException = false
            do {
                let res = try getPropertyThrowing(objVal, atomId: atomId)
                return (true, res)
            } catch VMError.jsException(let msg) {
                if hasPendingJSException {
                    hasPendingJSException = false
                    return (false, JSValue(raw: statePtr.pointee.exception))
                }
                let err = (try? makeErrorFromExceptionMessage(msg)) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            } catch {
                let err = (try? makeError(name: "Error", message: String(describing: error))) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            }
        }
    }

    public func setPropertyPreservingException(_ objVal: JSValue, atomId: UInt32, value: JSValue, strict: Bool = false) -> (ok: Bool, error: JSValue) {
        withBoundary {
            hasPendingJSException = false
            do {
                try setProperty(objVal, atomId: atomId, value: value, strict: strict)
                return (true, .undefined)
            } catch VMError.jsException(let msg) {
                if hasPendingJSException {
                    hasPendingJSException = false
                    return (false, JSValue(raw: statePtr.pointee.exception))
                }
                let err = (try? makeErrorFromExceptionMessage(msg)) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            } catch {
                let err = (try? makeError(name: "Error", message: String(describing: error))) ?? .undefined
                statePtr.pointee.exception = err.raw
                return (false, err)
            }
        }
    }

    // MARK: - Lossless UTF-16 <-> WTF-8 String Conversion (Preserving Unpaired Surrogates)

    /// Encode UTF-16 code units into WTF-8 bytes (standard UTF-8 for valid scalars + 3-byte CESU-8 for lone surrogates).
    public static func encodeUTF16ToWTF8(_ units: UnsafeBufferPointer<UInt16>) -> [UInt8] {
        guard !units.isEmpty, let base = units.baseAddress else { return [] }
        let byteLen = ch_utf16_to_wtf8_len(base, units.count, nil)
        return Array(unsafeUninitializedCapacity: byteLen) { buf, initializedCount in
            initializedCount = ch_utf16_to_wtf8(base, units.count, buf.baseAddress!)
        }
    }

    /// Decode WTF-8 bytes back into exact UTF-16 code units (preserving lone surrogates).
    public static func decodeWTF8ToUTF16(_ bytes: UnsafeBufferPointer<UInt8>) -> [UInt16] {
        guard !bytes.isEmpty, let base = bytes.baseAddress else { return [] }
        return Array(unsafeUninitializedCapacity: bytes.count) { buf, initializedCount in
            initializedCount = ch_wtf8_to_utf16(base, bytes.count, buf.baseAddress!)
        }
    }

    public func allocStringFromUTF16(_ ptr: UnsafePointer<UInt16>?, count: Int, oldGen: Bool = false) throws -> JSValue {
        try withBoundary {
            guard count > 0, let ptr else {
                return try allocStringInline(bytes: UnsafeBufferPointer(start: nil, count: 0), oldGen: oldGen)
            }
            var isAscii: Int32 = 0
            let byteLen = ch_utf16_to_wtf8_len(ptr, count, &isAscii)
            return try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: byteLen) { tmp in
                let written = ch_utf16_to_wtf8(ptr, count, tmp.baseAddress!)
                return try allocStringInline(bytes: UnsafeBufferPointer(start: tmp.baseAddress, count: written), oldGen: oldGen)
            }
        }
    }

    /// Provides zero-copy temporary access to the UTF-16 code units of `val` using the C 2-entry
    /// decode cache on `ChVmState` for strings >= 64 bytes and a stack buffer for shorter strings.
    /// `body` must not trigger a GC or overwrite the decode cache while reading the buffer.
    // @ref LLP 0001#string-utf-16-decode-cache -- the key is a cage offset, so each GC must drop the entries
    @inline(__always)
    func withStringUTF16<R>(_ val: JSValue, _ body: (UnsafeBufferPointer<UInt16>) throws -> R) rethrows -> R {
        var cachedPtr: UnsafePointer<UInt16>? = nil
        var cachedLen: UInt32 = 0
        if ch_string_utf16_cached(statePtr, val.raw, &cachedPtr, &cachedLen) != 0 {
            return try body(UnsafeBufferPointer(start: cachedPtr, count: Int(cachedLen)))
        }
        guard let bytes = readStringBytes(val), !bytes.isEmpty, let base = bytes.baseAddress else {
            return try body(UnsafeBufferPointer(start: nil, count: 0))
        }
        return try withUnsafeTemporaryAllocation(of: UInt16.self, capacity: bytes.count) { tmp in
            let written = ch_wtf8_to_utf16(base, bytes.count, tmp.baseAddress!)
            return try body(UnsafeBufferPointer(start: tmp.baseAddress, count: written))
        }
    }

    /// The UTF-16 code units of the string `val`, or an empty array for a value that is not a string.
    ///
    /// A string is WTF-8 bytes, so this decodes all of it. The two strings that were decoded last
    /// stay in `ChVmState.utf16CacheKey`/`utf16CacheBuf`, by the raw value of the string (its cage
    /// offset): a loop that reads one code unit of a non-ASCII string in each step (`s.charCodeAt(i)`,
    /// `s[i]`, `s.at(i)`, `s.codePointAt(i)`) then decodes the string one time.
    // @ref LLP 0001#string-utf-16-decode-cache -- the key is a cage offset, so each GC must drop the entries
    public func readStringUTF16(_ val: JSValue) -> [UInt16] {
        withBoundary {
            withStringUTF16(val) { Array($0) }
        }
    }

    /// Drops the entries of the C UTF-16 decode cache. Each GC calls this, because a GC can move or
    /// free the string of an entry and give its cage offset to a different string.
    @inline(__always)
    func clearUTF16DecodeCache() {
        ch_utf16_cache_clear(statePtr)
    }

    // MARK: - JSI Bridge Helpers

    private func jsiRecordError(_ error: Error) -> Int32 {
        if case VMError.outOfMemory = error { return CH_DISPATCH_OOM }
        if case HeapError.outOfMemory = error { return CH_DISPATCH_OOM }
        if case VMError.jsException(let msg) = error {
            if hasPendingJSException {
                hasPendingJSException = false
                return CH_DISPATCH_THROW
            }
            if let errObj = try? makeErrorFromExceptionMessage(msg) {
                statePtr.pointee.exception = errObj.raw
            } else {
                statePtr.pointee.exception = CH_ETAG_UNDEFINED
            }
            return CH_DISPATCH_THROW
        }
        if let errObj = try? makeError(name: "Error", message: String(describing: error)) {
            statePtr.pointee.exception = errObj.raw
        } else {
            statePtr.pointee.exception = CH_ETAG_UNDEFINED
        }
        return CH_DISPATCH_THROW
    }

    @inline(__always)
    func jsiCapture<T>(_ body: () throws -> T) -> (status: Int32, value: T?) {
        withBoundary {
            syncFromC()
            hasPendingJSException = false
            do {
                let v = try body()
                syncToC()
                return (CH_DISPATCH_OK, v)
            } catch {
                let st = jsiRecordError(error)
                syncToC()
                return (st, nil)
            }
        }
    }

    public func jsiRunLoadedModule(_ loaded: LoadedModule) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture { try run(loaded) }
        return (st, val ?? .undefined)
    }

    public func jsiDrainMicrotasks(maxTasks: Int) -> (status: Int32, done: Bool) {
        let (st, done) = jsiCapture { try drainMicrotasks(maxTasks: maxTasks) }
        return (st, done ?? false)
    }

    public func jsiInternAtom(utf8: UnsafeBufferPointer<UInt8>) -> UInt32 {
        withBoundary {
            atomTable.internUntrustedUTF8(utf8)
        }
    }

    public func jsiInternAtom(utf16: UnsafeBufferPointer<UInt16>) -> UInt32 {
        withBoundary {
            ch_jsi_intern_atom_utf16(statePtr, utf16.baseAddress, utf16.count)
        }
    }

    public func jsiInternAtom(fromString val: JSValue) -> UInt32 {
        withBoundary {
            let atom = ch_jsi_intern_atom_from_string(statePtr, val.raw)
            if atom != 0 { return atom }
            guard let s = readString(val) else { return atomTable.intern("") }
            return atomTable.intern(s)
        }
    }

    public func jsiInternAtom(fromSymbol val: JSValue) -> UInt32 {
        withBoundary {
            syncFromC()
            if let atom = symbolAtomId(val) { return atom }
            return internAtom("")
        }
    }

    public func jsiReadAtomUTF8(_ atomId: UInt32) -> String {
        withBoundary {
            let name = atomName(atomId)
            if name.hasPrefix(JSVM.symPrefix) {
                if let sym = lookupSymbolByAtomId(atomId) {
                    return symbolDescription(sym) ?? ""
                }
            }
            return name
        }
    }

    public func jsiReadAtomUTF16(_ atomId: UInt32) -> [UInt16] {
        Array(jsiReadAtomUTF8(atomId).utf16)
    }

    public func jsiSymbolToString(_ symVal: JSValue) -> String {
        withBoundary {
            syncFromC()
            let desc = symbolDescription(symVal) ?? ""
            return "Symbol(\(desc))"
        }
    }

    public func jsiBigIntToString(_ biVal: JSValue, radix: Int32) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let r = Int(radix)
            guard r >= 2 && r <= 36 else {
                throw VMError.jsException("RangeError: toString() radix must be between 2 and 36")
            }
            let s = bigIntToString(biVal, radix: r)
            return try allocString(s)
        }
        return (st, val ?? .undefined)
    }

    public func jsiJsonParse(utf8: UnsafeBufferPointer<UInt8>) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let strVal = try allocStringInline(bytes: utf8)
            return try jsonParse(strVal)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocObject() -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let ptr = try allocObjectCell(inlineCap: 4)
            return JSValue.object(ptr)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocObjectWithProto(_ protoVal: JSValue) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let protoPtr: HeapPtr32
            if protoVal.isNull {
                protoPtr = .null
            } else if protoVal.isObject || protoVal.isClosure, let p = protoVal.asPtr, !p.isNull {
                protoPtr = p
            } else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }
            let objPtr = try allocObjectCell(inlineCap: 4, proto: protoPtr)
            return JSValue.object(objPtr)
        }
        return (st, val ?? .undefined)
    }

    public func jsiSetPrototypeOf(_ objVal: JSValue, _ protoVal: JSValue) -> Int32 {
        let (st, _) = jsiCapture {
            guard protoVal.isNull || protoVal.isObject || protoVal.isClosure else {
                throw VMError.jsException("TypeError: Object prototype may only be an Object or null")
            }
            if objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_PROXY {
                    let ok = try proxySetPrototypeOf(proxy: objVal, proto: protoVal)
                    if !ok {
                        throw VMError.jsException("TypeError: 'setPrototypeOf' on proxy: trap returned falsish")
                    }
                    return
                }
            }
            if !setProtoChecked(objVal, protoVal) {
                throw VMError.jsException("TypeError: Cyclic __proto__ value or non-extensible object")
            }
        }
        return st
    }

    public func jsiGetPrototypeOf(_ objVal: JSValue) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            if objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_PROXY {
                    return try proxyGetPrototypeOf(proxy: objVal)
                }
            }
            return getPrototypeOfValue(objVal)
        }
        return (st, val ?? .null)
    }

    public func jsiGetProperty(_ objVal: JSValue, atomId: UInt32) -> (status: Int32, result: JSValue) {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty && atomId != 0 {
            var out: UInt64 = CH_ETAG_UNDEFINED
            if ch_plain_get_prop_cached(statePtr, statePtr.pointee.cageBase, objVal.raw, atomId, nil, 1, &out) == 1 {
                hasPendingJSException = false
                return (CH_DISPATCH_OK, JSValue(raw: out))
            }
        }
        let (st, val) = jsiCapture {
            try getPropertyThrowing(objVal, atomId: atomId)
        }
        return (st, val ?? .undefined)
    }

    public func jsiGetProperty(_ objVal: JSValue, nameVal: JSValue) -> (status: Int32, result: JSValue) {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty {
            let atom = ch_key_atom(statePtr, nameVal.raw, 0)
            if atom != 0 {
                var out: UInt64 = CH_ETAG_UNDEFINED
                let recordCache: Int32 = atom == CH_SHAPE_NONE ? 0 : 1
                if ch_plain_get_prop_cached(statePtr, statePtr.pointee.cageBase, objVal.raw, atom, nil, recordCache, &out) == 1 {
                    hasPendingJSException = false
                    return (CH_DISPATCH_OK, JSValue(raw: out))
                }
            }
        }
        let (st, val) = jsiCapture {
            let mark = tempRoots.count
            let objIdx = pushTempRoot(objVal)
            let nameIdx = pushTempRoot(nameVal)
            defer { popTempRoots(to: mark) }
            let atom = try toPropertyAtom(tempRoot(at: nameIdx))
            return try getPropertyThrowing(tempRoot(at: objIdx), atomId: atom)
        }
        return (st, val ?? .undefined)
    }

    public func jsiHasProperty(_ objVal: JSValue, atomId: UInt32) -> (status: Int32, has: Bool) {
        let (st, val) = jsiCapture {
            if objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_PROXY {
                    return try proxyHas(proxy: objVal, atomId: atomId)
                }
            }
            return hasPropertyAtom(objVal, atomId: atomId)
        }
        return (st, val ?? false)
    }

    public func jsiHasProperty(_ objVal: JSValue, nameVal: JSValue) -> (status: Int32, has: Bool) {
        let (st, val) = jsiCapture {
            let mark = tempRoots.count
            let objIdx = pushTempRoot(objVal)
            let nameIdx = pushTempRoot(nameVal)
            defer { popTempRoots(to: mark) }
            let atom = try toPropertyAtom(tempRoot(at: nameIdx))
            let curObj = tempRoot(at: objIdx)
            if curObj.isObject, let ptr = curObj.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_PROXY {
                    return try proxyHas(proxy: curObj, atomId: atom)
                }
            }
            return hasPropertyAtom(curObj, atomId: atom)
        }
        return (st, val ?? false)
    }

    public func jsiSetProperty(_ objVal: JSValue, atomId: UInt32, value: JSValue) -> Int32 {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty && atomId != 0 {
            if ch_plain_set_prop_cached(statePtr, objVal.raw, atomId, value.raw, 0, nil, 1) != 0 {
                hasPendingJSException = false
                return CH_DISPATCH_OK
            }
        }
        let (st, _) = jsiCapture {
            try setProperty(objVal, atomId: atomId, value: value, strict: true)
        }
        return st
    }

    public func jsiSetProperty(_ objVal: JSValue, nameVal: JSValue, value: JSValue) -> Int32 {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty {
            let atom = ch_key_atom(statePtr, nameVal.raw, 1)
            if atom != 0 {
                if ch_plain_set_prop_cached(statePtr, objVal.raw, atom, value.raw, 0, nil, 1) != 0 {
                    hasPendingJSException = false
                    return CH_DISPATCH_OK
                }
            }
        }
        let (st, _) = jsiCapture {
            let mark = tempRoots.count
            let objIdx = pushTempRoot(objVal)
            let nameIdx = pushTempRoot(nameVal)
            let valIdx = pushTempRoot(value)
            defer { popTempRoots(to: mark) }
            let atom = try toPropertyAtom(tempRoot(at: nameIdx))
            try setProperty(tempRoot(at: objIdx), atomId: atom, value: tempRoot(at: valIdx), strict: true)
        }
        return st
    }

    public func jsiDeleteProperty(_ objVal: JSValue, atomId: UInt32) -> Int32 {
        let (st, _) = jsiCapture {
            if objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_PROXY {
                    let ok = try proxyDeleteProperty(proxy: objVal, atomId: atomId)
                    if !ok {
                        throw VMError.jsException("TypeError: Failed to delete property")
                    }
                    return
                }
            }
            if !deleteProperty(objVal, atomId: atomId) {
                throw VMError.jsException("TypeError: Failed to delete property")
            }
        }
        return st
    }

    public func jsiDeleteProperty(_ objVal: JSValue, nameVal: JSValue) -> Int32 {
        let (st, _) = jsiCapture {
            let mark = tempRoots.count
            let objIdx = pushTempRoot(objVal)
            let nameIdx = pushTempRoot(nameVal)
            defer { popTempRoots(to: mark) }
            let atom = try toPropertyAtom(tempRoot(at: nameIdx))
            let curObj = tempRoot(at: objIdx)
            if curObj.isObject, let ptr = curObj.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_PROXY {
                    let ok = try proxyDeleteProperty(proxy: curObj, atomId: atom)
                    if !ok {
                        throw VMError.jsException("TypeError: Failed to delete property")
                    }
                    return
                }
            }
            if !deleteProperty(curObj, atomId: atom) {
                throw VMError.jsException("TypeError: Failed to delete property")
            }
        }
        return st
    }

    public func jsiGetPropertyNames(_ objVal: JSValue) -> (status: Int32, result: JSValue) {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty && !heap.gcStress {
            var outArr: UInt64 = CH_ETAG_UNDEFINED
            if ch_jsi_get_property_names_fast(statePtr, objVal.raw, &outArr) != 0 {
                hasPendingJSException = false
                return (CH_DISPATCH_OK, JSValue(raw: outArr))
            }
        }
        let (st, val) = jsiCapture {
            // General path: all enumerable string properties across prototype chain (deduplicated)
            let mark = tempRoots.count
            let startIdx = pushTempRoot(objVal)
            let outArr = try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let outIdx = pushTempRoot(outArr)
            defer { popTempRoots(to: mark) }

            var seen = Set<UTF8Key>()
            var cur = tempRoot(at: startIdx)
            var depth = 0
            while depth < 64 && !cur.isNull && !cur.isUndefined {
                let curIdx = pushTempRoot(cur)
                let namesArr = try ownPropertyNamesArray(tempRoot(at: curIdx), onlyEnumerable: true)
                let namesIdx = pushTempRoot(namesArr)
                let len = getArrayLikeLength(tempRoot(at: namesIdx))
                for i in 0..<len {
                    let k = getIndexedElement(tempRoot(at: namesIdx), index: i)
                    if k.isString, let s = readString(k), seen.insert(UTF8Key(s)).inserted {
                        try arrayPush(arrayVal: tempRoot(at: outIdx), element: k)
                    }
                }
                let curNow = tempRoot(at: curIdx)
                popTempRoots(to: curIdx)
                let nextProto = getPrototypeOfValue(curNow)
                if nextProto.isNull || nextProto.isUndefined { break }
                if let np = nextProto.asPtr, np == objectProto {
                    let pHdr = heap.rawPtr(np).load(as: ChCellHeader.self)
                    if shapes.orderedEntries(of: pHdr.extra, enumerableOnly: true).isEmpty { break }
                }
                cur = nextProto
                depth += 1
            }
            return tempRoot(at: outIdx)
        }
        return (st, val ?? .undefined)
    }

    public func jsiIsArray(_ objVal: JSValue) -> Bool {
        withBoundary { ch_jsi_is_array(statePtr, objVal.raw) != 0 }
    }

    public func jsiIsFunction(_ objVal: JSValue) -> Bool {
        withBoundary { ch_jsi_is_function(statePtr, objVal.raw) != 0 }
    }

    public func jsiAllocArray(length: Int) -> (status: Int32, result: JSValue) {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty && !heap.gcStress && length >= 0 && length <= 4096 {
            var outArr: UInt64 = CH_ETAG_UNDEFINED
            if ch_jsi_alloc_array_fast(statePtr, UInt32(length), &outArr) != 0 {
                hasPendingJSException = false
                return (CH_DISPATCH_OK, JSValue(raw: outArr))
            }
        }
        let (st, val) = jsiCapture {
            if length == 0 {
                return try allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            }
            if length > JSVM.denseArrayPreallocLimit {
                return try allocSparseArray(length: UInt32(min(length, Int(UInt32.max))))
            }
            let arr = try allocArray(capacity: length, elementsKind: UInt16(CH_ELEM_PACKED_SV))
            if let arrPtr = arr.asPtr {
                let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                arrCell.pointee.header.extra = UInt32(length)
                let stOff = arrCell.pointee.storage
                if stOff != 0 {
                    let stRaw = heap.rawPtr(HeapPtr32(unchecked: stOff))
                    let sa = stRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
                    sa.pointee.len = UInt32(length)
                    let slots = stRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    for i in 0..<length {
                        slots[i] = CH_SV_UNDEFINED
                    }
                }
            }
            return arr
        }
        return (st, val ?? .undefined)
    }

    public func jsiArraySize(_ arrVal: JSValue) -> (status: Int32, length: Int) {
        if threadSafetyMode == .unchecked && !validateForeignValues {
            var len: Int = 0
            if ch_jsi_array_size_fast(statePtr, arrVal.raw, &len) != 0 {
                hasPendingJSException = false
                return (CH_DISPATCH_OK, len)
            }
        }
        let (st, val) = jsiCapture {
            var fastLen: Int = 0
            if ch_jsi_array_size_fast(statePtr, arrVal.raw, &fastLen) != 0 { return fastLen }
            let lenVal = try getPropertyThrowing(arrVal, atomId: internAtom("length"))
            let n = try toNumberThrowing(lenVal)
            if !n.isFinite || n <= 0 { return 0 }
            return Int(trunc(min(n, Double(UInt32.max))))
        }
        return (st, val ?? 0)
    }

    public func jsiArrayGetIndex(_ arrVal: JSValue, index: Int) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let atom = internAtom(String(index))
            return try getPropertyThrowing(arrVal, atomId: atom)
        }
        return (st, val ?? .undefined)
    }

    public func jsiArraySetIndex(_ arrVal: JSValue, index: Int, value: JSValue) -> Int32 {
        let (st, _) = jsiCapture {
            let atom = internAtom(String(index))
            try setProperty(arrVal, atomId: atom, value: value, strict: true)
        }
        return st
    }

    public func jsiArrayPushMany(_ arrVal: JSValue, elements: UnsafeBufferPointer<UInt64>) -> (status: Int32, newLength: Int) {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty && !heap.gcStress {
            var newLen: Int = 0
            if ch_jsi_array_push_many_fast(statePtr, arrVal.raw, elements.baseAddress, elements.count, &newLen) != 0 {
                hasPendingJSException = false
                return (CH_DISPATCH_OK, newLen)
            }
        }
        let (st, val) = jsiCapture {
            let mark = tempRoots.count
            let arrIdx = pushTempRoot(arrVal)
            var elemRoots: [Int] = []
            elemRoots.reserveCapacity(elements.count)
            for raw in elements {
                elemRoots.append(pushTempRoot(JSValue(raw: raw)))
            }
            defer { popTempRoots(to: mark) }

            let curArr = tempRoot(at: arrIdx)
            if curArr.isObject, let ptr = curArr.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_ARRAY &&
                    (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) == 0 {
                    let curLen = Int(hdr.extra)
                    let newLen = curLen + elemRoots.count
                    let ac0 = heap.rawPtr(ptr).load(as: ChArrayCell.self)
                    if newLen <= JSVM.denseArrayLimit && ac0.storage != 0 && denseElementCount(ac0) == curLen {
                        for rIdx in elemRoots {
                            try arrayPush(arrayVal: tempRoot(at: arrIdx), element: tempRoot(at: rIdx))
                        }
                        let finalPtr = tempRoot(at: arrIdx).asPtr!
                        return Int(heap.rawPtr(finalPtr).load(as: ChCellHeader.self).extra)
                    }
                }
            }
            // General spec-compliant path (works for Proxies, sparse huge lengths, and RangeError at 2^32)
            let lenVal = try getPropertyThrowing(tempRoot(at: arrIdx), atomId: internAtom("length"))
            let lenNum = try toNumberThrowing(lenVal)
            var newSize: UInt64 = (lenNum.isFinite && lenNum > 0) ? UInt64(trunc(lenNum)) : 0
            for rIdx in elemRoots {
                let keyAtom = internAtom(String(newSize))
                try setProperty(tempRoot(at: arrIdx), atomId: keyAtom, value: tempRoot(at: rIdx), strict: true)
                newSize &+= 1
            }
            if newSize > UInt64(UInt32.max) {
                throw VMError.jsException("RangeError: Invalid array length")
            }
            try setProperty(tempRoot(at: arrIdx), atomId: internAtom("length"), value: .number(Double(newSize)), strict: true)
            return Int(newSize)
        }
        return (st, val ?? 0)
    }

    public func jsiAllocUint8Array(length: Int) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let (ta, _) = try allocTypedArray(kind: UInt16(CH_TA_UINT8), length: length)
            return ta
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocUint8Array(buffer: JSValue, byteOffset: Int, length: Int) -> (status: Int32, result: JSValue) {
        if threadSafetyMode == .unchecked && !validateForeignValues && !cStateDirty && !heap.gcStress &&
            !uint8ArrayProto.isNull && byteOffset >= 0 && length >= 0 &&
            byteOffset <= Int(UInt32.max) && length <= Int(UInt32.max) {
            var outTa: UInt64 = CH_ETAG_UNDEFINED
            if ch_jsi_alloc_uint8array_from_buffer_fast(statePtr, buffer.raw, UInt32(byteOffset), UInt32(length), &outTa) == 1 {
                hasPendingJSException = false
                return (CH_DISPATCH_OK, JSValue(raw: outTa))
            }
        }
        let (st, val) = jsiCapture {
            try ensureTypedArraysInstalled()
            guard buffer.isObject, let abPtr = buffer.asPtr, !abPtr.isNull else {
                throw VMError.jsException("TypeError: Expected ArrayBuffer")
            }
            let abCell = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
            guard UInt32(abCell.header.kind) == CH_CELL_ARRAY_BUFFER else {
                throw VMError.jsException("TypeError: Expected ArrayBuffer")
            }
            let abLen = (abCell.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 ? 0 : Int(abCell.header.extra)
            guard byteOffset >= 0 && length >= 0 && byteOffset + length <= abLen else {
                throw VMError.jsException("RangeError: Invalid typed array length or offset")
            }
            let mark = pushTempRoot(buffer)
            defer { popTempRoots(to: mark) }
            syncFromC()
            let taPtr = try heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: self)
            syncToC()
            let movedAb = tempRoot(at: mark).asPtr!
            let isOld = !heap.isInNursery(taPtr.raw)
            let ta = heap.rawPtr(taPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
            ta.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_TYPED_ARRAY),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: UInt16(CH_TA_UINT8),
                extra: UInt32(length)
            )
            ta.pointee.buffer = movedAb.raw
            ta.pointee.byteOffset = UInt32(byteOffset)
            heap.writeBarrier(container: taPtr.raw, stored: .object(movedAb))
            return JSValue.object(taPtr)
        }
        return (st, val ?? .undefined)
    }

    public func jsiCall(
        _ callee: JSValue,
        thisVal: JSValue,
        args: UnsafeBufferPointer<UInt64>
    ) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try args.withMemoryRebound(to: JSValue.self) { buf in
                try call(callee, thisVal: thisVal, argsBuf: buf)
            }
        }
        return (st, val ?? .undefined)
    }

    public func jsiConstruct(
        _ callee: JSValue,
        args: UnsafeBufferPointer<UInt64>
    ) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try args.withMemoryRebound(to: JSValue.self) { buf in
                try constructValue(callee, args: buf)
            }
        }
        return (st, val ?? .undefined)
    }

    public func jsiInstanceOf(_ objVal: JSValue, _ ctorVal: JSValue) -> (status: Int32, result: Bool) {
        let (st, val) = jsiCapture {
            instanceOf(objVal, ctorVal)
        }
        return (st, val ?? false)
    }

    private static func jsiErrorName(for kind: Int32) -> String {
        switch kind {
        case Int32(CH_JSI_ERR_EVAL.rawValue): return "EvalError"
        case Int32(CH_JSI_ERR_RANGE.rawValue): return "RangeError"
        case Int32(CH_JSI_ERR_REFERENCE.rawValue): return "ReferenceError"
        case Int32(CH_JSI_ERR_SYNTAX.rawValue): return "SyntaxError"
        case Int32(CH_JSI_ERR_TYPE.rawValue): return "TypeError"
        case Int32(CH_JSI_ERR_URI.rawValue): return "URIError"
        default: return "Error"
        }
    }

    public func jsiCreateError(kind: Int32, messageVal: JSValue) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let msg = try readString(messageVal) ?? toJSString(messageVal)
            return try makeError(name: Self.jsiErrorName(for: kind), message: msg)
        }
        return (st, val ?? .undefined)
    }

    public func jsiCreateError(kind: Int32, utf8: UnsafeBufferPointer<UInt8>) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            let msg = utf8.isEmpty ? "" : String(decoding: utf8, as: UTF8.self)
            return try makeError(name: Self.jsiErrorName(for: kind), message: msg)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocHostFunction(
        nameAtomId: UInt32,
        paramCount: Int,
        context: UnsafeMutableRawPointer,
        call: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try allocJsiHostFunctionLocked(
                nameAtomId: nameAtomId,
                paramCount: paramCount,
                context: context,
                call: call,
                release: release
            )
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocClass(
        nameAtomId: UInt32,
        paramCount: Int,
        superClass: JSValue,
        flags: UInt32,
        context: UnsafeMutableRawPointer,
        constructor: @escaping JsiHostFunctionCallFn,
        release: @escaping JsiHostFunctionReleaseFn
    ) -> (status: Int32, result: JSValue) {
        var ownershipTaken = false
        let (st, val) = jsiCapture {
            ownershipTaken = true
            return try allocJsiClass(
                nameAtomId: nameAtomId,
                paramCount: paramCount,
                superClass: superClass,
                allowCallWithoutNew: (flags & UInt32(CH_CLASS_ALLOW_CALL.rawValue)) != 0,
                context: context,
                constructor: constructor,
                release: release
            )
        }
        if !ownershipTaken {
            release(context)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocHostObject(
        context: UnsafeMutableRawPointer,
        get: @escaping JsiHostObjectGetFn,
        set: @escaping JsiHostObjectSetFn,
        keys: @escaping JsiHostObjectKeysFn,
        release: @escaping JsiHostObjectReleaseFn
    ) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try allocJsiHostObject(context: context, get: get, set: set, keys: keys, release: release)
        }
        return (st, val ?? .undefined)
    }

    public func jsiSetNativeState(
        _ objVal: JSValue,
        context: UnsafeMutableRawPointer?,
        release: JsiNativeStateReleaseFn?
    ) -> Int32 {
        let (st, _) = jsiCapture {
            try setNativeState(objVal, context: context, release: release)
        }
        return st
    }

    public func jsiAllocExternalArrayBuffer(
        data: UnsafeMutablePointer<UInt8>?,
        byteLength: Int,
        owner: UnsafeMutableRawPointer,
        dealloc: @escaping @convention(c) (UnsafeMutableRawPointer) -> Void
    ) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try allocExternalArrayBuffer(data: data, byteLength: byteLength, owner: owner, dealloc: dealloc)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocStringUTF8(_ bytes: UnsafeBufferPointer<UInt8>) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try allocStringInline(bytes: bytes)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocStringUTF16(_ ptr: UnsafePointer<UInt16>?, count: Int) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture {
            try allocStringFromUTF16(ptr, count: count)
        }
        return (st, val ?? .undefined)
    }

    public func jsiAllocBigInt(int64 value: Int64) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture { try allocBigInt(int64: value) }
        return (st, val ?? .undefined)
    }

    public func jsiAllocBigInt(uint64 value: UInt64) -> (status: Int32, result: JSValue) {
        let (st, val) = jsiCapture { try allocBigInt(uint64: value) }
        return (st, val ?? .undefined)
    }

    public func jsiSetSyntaxError(_ message: String) {
        withBoundary {
            syncFromC()
            if let err = try? makeError(name: "SyntaxError", message: message) {
                statePtr.pointee.exception = err.raw
            } else {
                statePtr.pointee.exception = CH_ETAG_UNDEFINED
            }
            syncToC()
        }
    }

    public func jsiLookupShapeSlot(shapeId: UInt32, atomId: UInt32) -> (slot: Int32, writable: Bool, hasLazyProps: Bool) {
        withBoundary {
            var flags: UInt8 = 0
            let slot = ch_jsi_lookup_shape_slot(statePtr, shapeId, atomId, &flags)
            return (slot, (flags & 1) != 0, (flags & 2) != 0)
        }
    }

    public func jsiReadShapeEnumerableKeys(shapeId: UInt32) -> [UInt32]? {
        withBoundary {
            withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 64) { stack in
                var heapBuf: UnsafeMutablePointer<UInt32>? = nil
                var count: Int = 0
                let res = ch_jsi_read_shape_enum_keys(statePtr, shapeId, stack.baseAddress, 64, &heapBuf, &count)
                defer { if let h = heapBuf { free(h) } }
                guard res > 0 else { return nil }
                if count == 0 { return [] }
                let base: UnsafePointer<UInt32> = heapBuf.map { UnsafePointer($0) } ?? UnsafePointer(stack.baseAddress!)
                return Array(UnsafeBufferPointer(start: base, count: count))
            }
        }
    }

    public func jsiDefineLazyProperties(
        _ objVal: JSValue,
        atoms: UnsafeBufferPointer<UInt32>,
        attrs: UnsafeBufferPointer<UInt8>,
        context: UnsafeMutableRawPointer,
        resolve: @escaping @convention(c) (UnsafeMutablePointer<ChVmState>?, UnsafeMutableRawPointer?, UInt64, UInt32, UnsafeMutablePointer<UInt64>?) -> Int32,
        release: @escaping @convention(c) (UnsafeMutableRawPointer?) -> Void
    ) -> (status: Int32, ok: Bool) {
        let (st, ok) = jsiCapture {
            try defineLazyPropertiesByAtoms(
                on: objVal,
                atoms: atoms,
                attrs: attrs,
                onRelease: { release(context) }
            ) { vm, obj, atomId in
                var outRaw: UInt64 = CH_ETAG_UNDEFINED
                vm.syncToC()
                let status = resolve(vm.statePtr, context, obj.raw, atomId, &outRaw)
                vm.syncFromC()
                if status != CH_DISPATCH_OK {
                    if status == CH_DISPATCH_OOM { throw VMError.outOfMemory }
                    vm.hasPendingJSException = true
                    throw VMError.jsException(vm.safeExceptionSummary(JSValue(raw: vm.statePtr.pointee.exception)))
                }
                return JSValue(raw: outRaw)
            }
        }
        return (st, ok ?? false)
    }

    public func jsiHeapInfo() -> ChJsiHeapInfo {
        withBoundary {
            syncFromC()
            return ChJsiHeapInfo(
                nurseryUsedBytes: Int64(heap.nurseryUsedBytes),
                nurseryCapacityBytes: Int64(heap.nurseryCapacityBytes),
                oldUsedBytes: Int64(heap.oldUsedBytes),
                oldCapacityBytes: Int64(heap.oldCapacityBytes),
                externalBytes: Int64(heap.externalBytes + heap.explicitExternalPressureBytes + externalMemoryPressureBytes),
                minorGcCount: Int64(heap.minorGCs),
                majorGcCount: Int64(heap.majorGCs)
            )
        }
    }
}
