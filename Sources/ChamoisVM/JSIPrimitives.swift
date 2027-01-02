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

struct WeakObjectSlot {
    var target: HeapPtr32
    var tag: UInt64
    var generation: UInt32
    var occupied: Bool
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

    // MARK: - Arbitrary-Precision BigInt (CH_CELL_BIGINT)

    struct BigIntParts {
        var isNegative: Bool
        var limbs: [UInt64] // normalized: no trailing zero limbs; 0n is (false, [])

        static let zero = BigIntParts(isNegative: false, limbs: [])

        mutating func normalize() {
            while let last = limbs.last, last == 0 {
                limbs.removeLast()
            }
            if limbs.isEmpty {
                isNegative = false
            }
        }

        var isZero: Bool { limbs.isEmpty }
    }

    public func allocBigInt(int64 value: Int64) throws -> JSValue {
        try withBoundary {
            if value == 0 {
                return try allocBigIntParts(.zero)
            }
            if value < 0 {
                let mag: UInt64 = value == Int64.min ? (UInt64(1) << 63) : UInt64(-value)
                return try allocBigIntParts(BigIntParts(isNegative: true, limbs: [mag]))
            }
            return try allocBigIntParts(BigIntParts(isNegative: false, limbs: [UInt64(value)]))
        }
    }

    public func allocBigInt(uint64 value: UInt64) throws -> JSValue {
        try withBoundary {
            if value == 0 {
                return try allocBigIntParts(.zero)
            }
            return try allocBigIntParts(BigIntParts(isNegative: false, limbs: [value]))
        }
    }

    func allocBigIntParts(_ rawParts: BigIntParts) throws -> JSValue {
        var parts = rawParts
        parts.normalize()
        let limbCount = parts.limbs.count
        let bytes = MemoryLayout<ChBigIntCell>.stride + limbCount * 8
        syncFromC()
        let ptr = try heap.alloc(bytes: bytes, roots: self)
        syncToC()

        let isOld = !heap.isInNursery(ptr.raw)
        let raw = heap.rawPtr(ptr)
        let cell = raw.assumingMemoryBound(to: ChBigIntCell.self)
        cell.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_BIGINT),
            flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: parts.isNegative ? 1 : 0,
            extra: UInt32(limbCount)
        )
        if limbCount > 0 {
            let dst = raw.advanced(by: MemoryLayout<ChBigIntCell>.stride).assumingMemoryBound(to: UInt64.self)
            for i in 0..<limbCount {
                dst[i] = parts.limbs[i]
            }
        }
        return .cell(ptr)
    }

    func readBigIntParts(_ val: JSValue) -> BigIntParts? {
        guard val.isCell, let ptr = val.asPtr, !ptr.isNull else { return nil }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_BIGINT else { return nil }
        let count = Int(hdr.extra)
        var limbs: [UInt64] = []
        limbs.reserveCapacity(count)
        if count > 0 {
            let src = raw.advanced(by: MemoryLayout<ChBigIntCell>.stride).assumingMemoryBound(to: UInt64.self)
            for i in 0..<count { limbs.append(src[i]) }
        }
        return BigIntParts(isNegative: (hdr.aux & 1) != 0 && count > 0, limbs: limbs)
    }

    public func bigIntIsInt64(_ val: JSValue) -> Bool {
        withBoundary { bigIntToInt64(val) != nil }
    }

    public func bigIntIsUInt64(_ val: JSValue) -> Bool {
        withBoundary { bigIntToUInt64(val) != nil }
    }

    public func bigIntToInt64(_ val: JSValue) -> Int64? {
        withBoundary {
            guard let p = readBigIntParts(val) else { return nil }
            if p.limbs.isEmpty { return 0 }
            if p.limbs.count > 1 { return nil }
            let mag = p.limbs[0]
            if p.isNegative {
                let minMag: UInt64 = 1 << 63
                if mag > minMag { return nil }
                if mag == minMag { return Int64.min }
                return -Int64(mag)
            } else {
                if mag > UInt64(Int64.max) { return nil }
                return Int64(mag)
            }
        }
    }

    public func bigIntToUInt64(_ val: JSValue) -> UInt64? {
        withBoundary {
            guard let p = readBigIntParts(val) else { return nil }
            if p.isNegative { return nil }
            if p.limbs.isEmpty { return 0 }
            if p.limbs.count > 1 { return nil }
            return p.limbs[0]
        }
    }

    public func bigIntToUInt64Truncating(_ val: JSValue) -> UInt64 {
        withBoundary {
            guard let p = readBigIntParts(val), !p.limbs.isEmpty else { return 0 }
            let low = p.limbs[0]
            return p.isNegative ? (0 &- low) : low
        }
    }

    public func bigIntToInt64Truncating(_ val: JSValue) -> Int64 {
        Int64(bitPattern: bigIntToUInt64Truncating(val))
    }

    public func bigIntEquals(_ a: JSValue, _ b: JSValue) -> Bool {
        withBoundary {
            if a == b { return isBigIntValue(a) }
            guard let pa = readBigIntParts(a), let pb = readBigIntParts(b) else { return false }
            return pa.isNegative == pb.isNegative && pa.limbs == pb.limbs
        }
    }

    static func compareMag(_ a: [UInt64], _ b: [UInt64]) -> Int {
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            if a[i] != b[i] { return a[i] < b[i] ? -1 : 1 }
        }
        return 0
    }

    static func addMag(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        let n = max(a.count, b.count)
        var out: [UInt64] = []
        out.reserveCapacity(n + 1)
        var carry: UInt64 = 0
        for i in 0..<n {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            let (s1, c1) = av.addingReportingOverflow(bv)
            let (s2, c2) = s1.addingReportingOverflow(carry)
            out.append(s2)
            carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
        }
        if carry != 0 { out.append(carry) }
        return out
    }

    /// Precondition: `compareMag(a, b) >= 0`.
    static func subMag(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var out: [UInt64] = []
        out.reserveCapacity(a.count)
        var borrow: UInt64 = 0
        for i in 0..<a.count {
            let av = a[i]
            let bv = i < b.count ? b[i] : 0
            let (d1, b1) = av.subtractingReportingOverflow(bv)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            out.append(d2)
            borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
        }
        while let last = out.last, last == 0 { out.removeLast() }
        return out
    }

    static func mulMag(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        if a.isEmpty || b.isEmpty { return [] }
        var out = Array<UInt64>(repeating: 0, count: a.count + b.count)
        for i in 0..<a.count {
            var carry: UInt64 = 0
            let ai = a[i]
            for j in 0..<b.count {
                let prod = ai.multipliedFullWidth(by: b[j])
                let (s1, c1) = out[i + j].addingReportingOverflow(prod.low)
                let (s2, c2) = s1.addingReportingOverflow(carry)
                out[i + j] = s2
                carry = prod.high &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
            }
            out[i + b.count] &+= carry
        }
        while let last = out.last, last == 0 { out.removeLast() }
        return out
    }

    static func divModMag(_ a: [UInt64], _ b: [UInt64]) -> (q: [UInt64], r: [UInt64]) {
        let cmp = compareMag(a, b)
        if cmp < 0 { return ([], a) }
        if cmp == 0 { return ([1], []) }
        if b.count == 1 {
            let divisor = b[0]
            var q = Array<UInt64>(repeating: 0, count: a.count)
            var rem: UInt64 = 0
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                let (quo, r) = divisor.dividingFullWidth((high: rem, low: a[i]))
                q[i] = quo
                rem = r
            }
            while let last = q.last, last == 0 { q.removeLast() }
            return (q, rem == 0 ? [] : [rem])
        }
        // Binary long division on magnitudes (exact for any limb count)
        let totalBits = a.count * 64
        var q = Array<UInt64>(repeating: 0, count: a.count)
        var r: [UInt64] = []
        for bitIdx in stride(from: totalBits - 1, through: 0, by: -1) {
            // r = (r << 1) | bit(a, bitIdx)
            let wordIdx = bitIdx >> 6
            let bitOff = bitIdx & 63
            let inBit: UInt64 = (a[wordIdx] >> bitOff) & 1
            var carry = inBit
            for k in 0..<r.count {
                let nextCarry = r[k] >> 63
                r[k] = (r[k] << 1) | carry
                carry = nextCarry
            }
            if carry != 0 { r.append(carry) }
            if compareMag(r, b) >= 0 {
                r = subMag(r, b)
                q[wordIdx] |= (UInt64(1) << bitOff)
            }
        }
        while let last = q.last, last == 0 { q.removeLast() }
        while let last = r.last, last == 0 { r.removeLast() }
        return (q, r)
    }

    static func addParts(_ a: BigIntParts, _ b: BigIntParts) -> BigIntParts {
        if a.isNegative == b.isNegative {
            var res = BigIntParts(isNegative: a.isNegative, limbs: addMag(a.limbs, b.limbs))
            res.normalize()
            return res
        }
        let cmp = compareMag(a.limbs, b.limbs)
        if cmp == 0 { return .zero }
        if cmp > 0 {
            return BigIntParts(isNegative: a.isNegative, limbs: subMag(a.limbs, b.limbs))
        }
        return BigIntParts(isNegative: b.isNegative, limbs: subMag(b.limbs, a.limbs))
    }

    static func subParts(_ a: BigIntParts, _ b: BigIntParts) -> BigIntParts {
        var negB = b
        if !negB.isZero { negB.isNegative.toggle() }
        return addParts(a, negB)
    }

    static func toTwosComplement(_ p: BigIntParts, wordCount: Int) -> [UInt64] {
        var words = Array<UInt64>(repeating: 0, count: wordCount)
        for i in 0..<min(wordCount, p.limbs.count) {
            words[i] = p.limbs[i]
        }
        if p.isNegative {
            var carry: UInt64 = 1
            for i in 0..<wordCount {
                let inv = ~words[i]
                let (s, c) = inv.addingReportingOverflow(carry)
                words[i] = s
                carry = c ? 1 : 0
            }
        }
        return words
    }

    static func fromTwosComplement(_ words: [UInt64], isNegative: Bool) -> BigIntParts {
        if !isNegative {
            var p = BigIntParts(isNegative: false, limbs: words)
            p.normalize()
            return p
        }
        var mag = words
        var carry: UInt64 = 1
        for i in 0..<mag.count {
            let inv = ~mag[i]
            let (s, c) = inv.addingReportingOverflow(carry)
            mag[i] = s
            carry = c ? 1 : 0
        }
        if carry != 0 { mag.append(carry) }
        var p = BigIntParts(isNegative: true, limbs: mag)
        p.normalize()
        return p
    }

    static func shiftLeftParts(_ a: BigIntParts, by bits: Int) -> BigIntParts {
        if a.isZero || bits == 0 { return a }
        let wordShift = bits >> 6
        let bitShift = bits & 63
        var out = Array<UInt64>(repeating: 0, count: a.limbs.count + wordShift + 1)
        if bitShift == 0 {
            for i in 0..<a.limbs.count { out[i + wordShift] = a.limbs[i] }
        } else {
            var carry: UInt64 = 0
            for i in 0..<a.limbs.count {
                out[i + wordShift] = (a.limbs[i] << bitShift) | carry
                carry = a.limbs[i] >> (64 - bitShift)
            }
            out[a.limbs.count + wordShift] = carry
        }
        var p = BigIntParts(isNegative: a.isNegative, limbs: out)
        p.normalize()
        return p
    }

    static func shiftRightParts(_ a: BigIntParts, by bits: Int) -> BigIntParts {
        if a.isZero || bits == 0 { return a }
        let wordShift = bits >> 6
        let bitShift = bits & 63
        if wordShift >= a.limbs.count {
            return a.isNegative ? BigIntParts(isNegative: true, limbs: [1]) : .zero
        }
        var shiftedLowRemainder = false
        if a.isNegative {
            for i in 0..<wordShift where a.limbs[i] != 0 { shiftedLowRemainder = true; break }
            if !shiftedLowRemainder && bitShift > 0 {
                let mask = (UInt64(1) << bitShift) - 1
                if (a.limbs[wordShift] & mask) != 0 { shiftedLowRemainder = true }
            }
        }
        let newCount = a.limbs.count - wordShift
        var out = Array<UInt64>(repeating: 0, count: newCount)
        if bitShift == 0 {
            for i in 0..<newCount { out[i] = a.limbs[i + wordShift] }
        } else {
            for i in 0..<newCount {
                let lo = a.limbs[i + wordShift] >> bitShift
                let hi = (i + wordShift + 1 < a.limbs.count) ? (a.limbs[i + wordShift + 1] << (64 - bitShift)) : 0
                out[i] = lo | hi
            }
        }
        var p = BigIntParts(isNegative: a.isNegative, limbs: out)
        p.normalize()
        if a.isNegative && shiftedLowRemainder {
            p = addParts(p, BigIntParts(isNegative: true, limbs: [1]))
        }
        return p
    }

    func bigIntBinaryOp(op: UInt32, lhs: JSValue, rhs: JSValue) throws -> JSValue {
        let mark = tempRoots.count
        let lIdx = pushTempRoot(lhs)
        let rIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }

        // Unary BigInt ops (apply ToPrimitive(hint: number) first for wrapped BigInt objects).
        // CH_OP_MOVE is ToNumeric (`ch_slow_to_numeric`).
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
            if op == UInt32(CH_OP_NEG.rawValue) {
                guard var p = readBigIntParts(v) else {
                    let n = try toNumberThrowing(v)
                    return .number(-n)
                }
                if !p.isZero { p.isNegative.toggle() }
                return try allocBigIntParts(p)
            }
            if op == UInt32(CH_OP_BIT_NOT.rawValue) {
                guard let p = readBigIntParts(v) else {
                    let n = try toNumberThrowing(v)
                    return .number(Double(~ch_f64_to_i32(n)))
                }
                var plusOne = Self.addParts(p, BigIntParts(isNegative: false, limbs: [1]))
                if !plusOne.isZero { plusOne.isNegative.toggle() }
                return try allocBigIntParts(plusOne)
            }
            if op == UInt32(CH_OP_INC_REG.rawValue) {
                guard let p = readBigIntParts(v) else {
                    let n = try toNumberThrowing(v)
                    return .number(n + 1.0)
                }
                return try allocBigIntParts(Self.addParts(p, BigIntParts(isNegative: false, limbs: [1])))
            }
            guard let p = readBigIntParts(v) else {
                let n = try toNumberThrowing(v)
                return .number(n - 1.0)
            }
            return try allocBigIntParts(Self.subParts(p, BigIntParts(isNegative: false, limbs: [1])))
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
        guard lIsBI && rIsBI, let a = readBigIntParts(lv), let b = readBigIntParts(rv) else {
            throw VMError.jsException("TypeError: Cannot mix BigInt and other types, use explicit conversions")
        }

        switch op {
        case UInt32(CH_OP_ADD.rawValue):
            return try allocBigIntParts(Self.addParts(a, b))
        case UInt32(CH_OP_SUB.rawValue):
            return try allocBigIntParts(Self.subParts(a, b))
        case UInt32(CH_OP_MUL.rawValue):
            let prod = Self.mulMag(a.limbs, b.limbs)
            return try allocBigIntParts(BigIntParts(isNegative: (a.isNegative != b.isNegative) && !prod.isEmpty, limbs: prod))
        case UInt32(CH_OP_DIV.rawValue):
            if b.isZero { throw VMError.jsException("RangeError: Division by zero") }
            let (q, _) = Self.divModMag(a.limbs, b.limbs)
            return try allocBigIntParts(BigIntParts(isNegative: (a.isNegative != b.isNegative) && !q.isEmpty, limbs: q))
        case UInt32(CH_OP_MOD.rawValue):
            if b.isZero { throw VMError.jsException("RangeError: Division by zero") }
            let (_, r) = Self.divModMag(a.limbs, b.limbs)
            return try allocBigIntParts(BigIntParts(isNegative: a.isNegative && !r.isEmpty, limbs: r))
        case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue):
            let words = max(a.limbs.count, b.limbs.count) + 1
            let wa = Self.toTwosComplement(a, wordCount: words)
            let wb = Self.toTwosComplement(b, wordCount: words)
            var out = Array<UInt64>(repeating: 0, count: words)
            let negRes: Bool
            if op == UInt32(CH_OP_BIT_AND.rawValue) {
                for i in 0..<words { out[i] = wa[i] & wb[i] }
                negRes = a.isNegative && b.isNegative
            } else if op == UInt32(CH_OP_BIT_OR.rawValue) {
                for i in 0..<words { out[i] = wa[i] | wb[i] }
                negRes = a.isNegative || b.isNegative
            } else {
                for i in 0..<words { out[i] = wa[i] ^ wb[i] }
                negRes = a.isNegative != b.isNegative
            }
            return try allocBigIntParts(Self.fromTwosComplement(out, isNegative: negRes))
        case UInt32(CH_OP_SHL.rawValue):
            guard let shift64 = bigIntToInt64(rv), abs(shift64) <= 1_000_000 else {
                throw VMError.jsException("RangeError: Maximum BigInt size exceeded")
            }
            if shift64 >= 0 {
                return try allocBigIntParts(Self.shiftLeftParts(a, by: Int(shift64)))
            } else {
                return try allocBigIntParts(Self.shiftRightParts(a, by: Int(-shift64)))
            }
        case UInt32(CH_OP_SHR.rawValue):
            guard let shift64 = bigIntToInt64(rv), abs(shift64) <= 1_000_000 else {
                throw VMError.jsException("RangeError: Maximum BigInt size exceeded")
            }
            if shift64 >= 0 {
                return try allocBigIntParts(Self.shiftRightParts(a, by: Int(shift64)))
            } else {
                return try allocBigIntParts(Self.shiftLeftParts(a, by: Int(-shift64)))
            }
        case UInt32(CH_OP_USHR.rawValue):
            throw VMError.jsException("TypeError: BigInts have no unsigned right shift, use >> instead")
        default:
            throw VMError.jsException("TypeError: Unsupported BigInt operation")
        }
    }

    func bigIntPow(_ baseVal: JSValue, _ expVal: JSValue) throws -> JSValue {
        guard let base = readBigIntParts(baseVal), let exp = readBigIntParts(expVal) else {
            throw VMError.jsException("TypeError: Cannot mix BigInt and other types, use explicit conversions")
        }
        if exp.isNegative {
            throw VMError.jsException("RangeError: Exponent must be positive")
        }
        if exp.isZero { return try allocBigInt(int64: 1) }
        if base.isZero { return try allocBigInt(int64: 0) }
        if base.limbs == [1] {
            let odd = (exp.limbs[0] & 1) != 0
            return try allocBigInt(int64: (base.isNegative && odd) ? -1 : 1)
        }
        guard let e = bigIntToUInt64(expVal), e <= 1_000_000 else {
            throw VMError.jsException("RangeError: Maximum BigInt size exceeded")
        }
        var result = BigIntParts(isNegative: false, limbs: [1])
        var cur = base
        var n = e
        while n > 0 {
            if (n & 1) != 0 {
                let prod = Self.mulMag(result.limbs, cur.limbs)
                result = BigIntParts(isNegative: (result.isNegative != cur.isNegative) && !prod.isEmpty, limbs: prod)
            }
            n >>= 1
            if n > 0 {
                let sq = Self.mulMag(cur.limbs, cur.limbs)
                cur = BigIntParts(isNegative: false, limbs: sq)
                if cur.limbs.count > 16_384 {
                    throw VMError.jsException("RangeError: Maximum BigInt size exceeded")
                }
            }
        }
        return try allocBigIntParts(result)
    }

    func bigIntToDouble(_ p: BigIntParts) -> Double {
        if p.isZero { return 0.0 }
        var acc = 0.0
        let scale = 18446744073709551616.0 // 2^64
        for i in stride(from: p.limbs.count - 1, through: 0, by: -1) {
            acc = acc * scale + Double(p.limbs[i])
        }
        return p.isNegative ? -acc : acc
    }

    func bigIntCompareToNumber(_ p: BigIntParts, _ d: Double) -> Int? {
        if d.isNaN { return nil }
        if d.isInfinite { return d > 0 ? -1 : 1 }
        if d == 0.0 {
            if p.isZero { return 0 }
            return p.isNegative ? -1 : 1
        }
        let dNeg = d < 0
        if p.isZero { return dNeg ? 1 : -1 }
        if p.isNegative != dNeg { return p.isNegative ? -1 : 1 }
        let absD = fabs(d)
        let floorD = floor(absD)
        let hasFrac = absD != floorD
        // Decompose exact integer magnitude of floorD (IEEE 754 binary float)
        let bits = floorD.bitPattern
        let exp = Int((bits >> 52) & 0x7FF) - 1023
        let mant = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000
        var dParts: BigIntParts
        if floorD == 0.0 {
            dParts = .zero
        } else if exp >= 52 {
            dParts = Self.shiftLeftParts(BigIntParts(isNegative: false, limbs: [mant]), by: exp - 52)
        } else {
            let shifted = mant >> (52 - exp)
            dParts = BigIntParts(isNegative: false, limbs: shifted == 0 ? [] : [shifted])
        }
        var magCmp = Self.compareMag(p.limbs, dParts.limbs)
        if magCmp == 0 && hasFrac {
            // |p| == floor(|d|) < |d|
            magCmp = -1
        }
        return p.isNegative ? -magCmp : magCmp
    }

    func bigIntEqualsNumber(_ biVal: JSValue, _ d: Double) -> Bool {
        guard d.isFinite && trunc(d) == d, let p = readBigIntParts(biVal) else { return false }
        return bigIntCompareToNumber(p, d) == 0
    }

    func compareBigInt(_ a: JSValue, _ b: JSValue) -> Int {
        guard let pa = readBigIntParts(a), let pb = readBigIntParts(b) else { return 0 }
        if pa.isNegative != pb.isNegative { return pa.isNegative ? -1 : 1 }
        let mag = Self.compareMag(pa.limbs, pb.limbs)
        return pa.isNegative ? -mag : mag
    }

    func compareBigIntLessThan(_ lhs: JSValue, _ rhs: JSValue) throws -> Bool? {
        let mark = tempRoots.count
        let lIdx = pushTempRoot(lhs)
        let rIdx = pushTempRoot(rhs)
        defer { popTempRoots(to: mark) }

        var a = tempRoot(at: lIdx)
        var b = tempRoot(at: rIdx)
        if a.isString {
            guard let parsed = try? parseBigIntFromString(readString(a) ?? "") else { return nil }
            tempRoots[lIdx] = parsed
            a = parsed
        }
        if b.isString {
            guard let parsed = try? parseBigIntFromString(readString(b) ?? "") else { return nil }
            tempRoots[rIdx] = parsed
            b = parsed
        }
        if isBigIntValue(a) && isBigIntValue(b) {
            return compareBigInt(a, b) < 0
        }
        if isBigIntValue(a), let pa = readBigIntParts(a) {
            let nb = try toNumberThrowing(b)
            guard let cmp = bigIntCompareToNumber(pa, nb) else { return nil }
            return cmp < 0
        }
        if isBigIntValue(b), let pb = readBigIntParts(b) {
            let na = try toNumberThrowing(a)
            guard let cmp = bigIntCompareToNumber(pb, na) else { return nil }
            return cmp > 0
        }
        return nil
    }

    public func bigIntToString(_ val: JSValue, radix: Int = 10) -> String {
        withBoundary {
            guard let p = readBigIntParts(val) else { return "0" }
            if p.isZero { return "0" }
            let digits: [UInt8] = Array("0123456789abcdefghijklmnopqrstuvwxyz".utf8)
            let r = UInt64(max(2, min(36, radix)))
            if p.limbs.count == 1 {
                let s = String(p.limbs[0], radix: Int(r))
                return p.isNegative ? "-" + s : s
            }
            var cur = p.limbs
            var chars: [UInt8] = []
            while !cur.isEmpty {
                var rem: UInt64 = 0
                for i in stride(from: cur.count - 1, through: 0, by: -1) {
                    let (q, r2) = r.dividingFullWidth((high: rem, low: cur[i]))
                    cur[i] = q
                    rem = r2
                }
                while let last = cur.last, last == 0 { cur.removeLast() }
                chars.append(digits[Int(rem)])
            }
            if p.isNegative { chars.append(UInt8(ascii: "-")) }
            chars.reverse()
            return String(decoding: chars, as: UTF8.self)
        }
    }

    public func parseBigIntFromString(_ raw: String) throws -> JSValue {
        try withBoundary {
            let trimmed = Self.trimJSWhitespace(raw)
            if trimmed.isEmpty { return try allocBigIntParts(.zero) }
            let bytes = Array(trimmed.utf8)
            var idx = 0
            var isNeg = false
            var hasSign = false
            if bytes[0] == UInt8(ascii: "-") { isNeg = true; hasSign = true; idx = 1 }
            else if bytes[0] == UInt8(ascii: "+") { hasSign = true; idx = 1 }

            var radix: UInt64 = 10
            if !hasSign && idx + 1 < bytes.count && bytes[idx] == UInt8(ascii: "0") {
                let c1 = bytes[idx + 1]
                if c1 == UInt8(ascii: "x") || c1 == UInt8(ascii: "X") { radix = 16; idx += 2 }
                else if c1 == UInt8(ascii: "b") || c1 == UInt8(ascii: "B") { radix = 2; idx += 2 }
                else if c1 == UInt8(ascii: "o") || c1 == UInt8(ascii: "O") { radix = 8; idx += 2 }
            }
            guard idx < bytes.count else {
                throw VMError.jsException("SyntaxError: Cannot convert \(raw) to a BigInt")
            }
            var limbs: [UInt64] = []
            for i in idx..<bytes.count {
                let b = bytes[i]
                let d: UInt64
                if b >= 0x30 && b <= 0x39 { d = UInt64(b - 0x30) }
                else if b >= 0x41 && b <= 0x46 { d = UInt64(b - 0x41 + 10) }
                else if b >= 0x61 && b <= 0x66 { d = UInt64(b - 0x61 + 10) }
                else {
                    throw VMError.jsException("SyntaxError: Cannot convert \(raw) to a BigInt")
                }
                guard d < radix else {
                    throw VMError.jsException("SyntaxError: Cannot convert \(raw) to a BigInt")
                }
                var carry = d
                for k in 0..<limbs.count {
                    let prod = limbs[k].multipliedFullWidth(by: radix)
                    let (lo, c1) = prod.low.addingReportingOverflow(carry)
                    limbs[k] = lo
                    carry = prod.high &+ (c1 ? 1 : 0)
                }
                if carry != 0 { limbs.append(carry) }
            }
            return try allocBigIntParts(BigIntParts(isNegative: isNeg && !limbs.isEmpty, limbs: limbs))
        }
    }

    public func toBigIntThrowing(_ val: JSValue) throws -> JSValue {
        if isBigIntValue(val) { return val }
        if val.isUndefined || val.isNull || val.isNumber || isSymbolValue(val) {
            throw VMError.jsException("TypeError: Cannot convert \(toDisplayString(val)) to a BigInt")
        }
        if let b = val.asBool { return try allocBigInt(int64: b ? 1 : 0) }
        if val.isString { return try parseBigIntFromString(readString(val) ?? "") }
        let prim = try toPrimitiveThrowing(val, hint: .number)
        return try toBigIntThrowing(prim)
    }

    func installBigIntBuiltin() throws {
        let bigIntCtor = try registerNativeFunction({ vm, _, args in
            let arg = args.isEmpty ? .undefined : args[0]
            if vm.isBigIntValue(arg) { return arg }
            if let n = arg.asNumber {
                guard n.isFinite && trunc(n) == n else {
                    throw VMError.jsException("RangeError: The number \(vm.toDisplayString(arg)) cannot be converted to a BigInt because it is not an integer")
                }
                if n == 0.0 { return try vm.allocBigInt(int64: 0) }
                let neg = n < 0
                let absN = fabs(n)
                let bits = absN.bitPattern
                let exp = Int((bits >> 52) & 0x7FF) - 1023
                let mant = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000
                let parts: BigIntParts
                if exp >= 52 {
                    parts = Self.shiftLeftParts(BigIntParts(isNegative: neg, limbs: [mant]), by: exp - 52)
                } else {
                    parts = BigIntParts(isNegative: neg, limbs: [mant >> (52 - exp)])
                }
                return try vm.allocBigIntParts(parts)
            }
            if let b = arg.asBool { return try vm.allocBigInt(int64: b ? 1 : 0) }
            if arg.isString { return try vm.parseBigIntFromString(vm.readString(arg) ?? "") }
            if arg.isObject || arg.isClosure {
                let prim = try vm.toPrimitiveThrowing(arg, hint: .number)
                if let n = prim.asNumber {
                    guard n.isFinite && trunc(n) == n else {
                        throw VMError.jsException("RangeError: Cannot convert non-integer number to BigInt")
                    }
                    if n == 0.0 { return try vm.allocBigInt(int64: 0) }
                    let neg = n < 0
                    let bits = fabs(n).bitPattern
                    let exp = Int((bits >> 52) & 0x7FF) - 1023
                    let mant = (bits & 0x000F_FFFF_FFFF_FFFF) | 0x0010_0000_0000_0000
                    let parts = exp >= 52
                        ? Self.shiftLeftParts(BigIntParts(isNegative: neg, limbs: [mant]), by: exp - 52)
                        : BigIntParts(isNegative: neg, limbs: [mant >> (52 - exp)])
                    return try vm.allocBigIntParts(parts)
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

        try defineMethod(bigIntCtor, "asUintN", length: 2) { vm, _, args in
            let mark = vm.tempRoots.count
            let biArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let bitsU64 = try toBigIntBitsIndex(vm, args.count > 0 ? args[0] : .undefined)
            let bi = try vm.toBigIntThrowing(biArgIdx >= 0 ? vm.tempRoot(at: biArgIdx) : .undefined)
            guard let p = vm.readBigIntParts(bi) else { return try vm.allocBigInt(int64: 0) }
            if bitsU64 == 0 { return try vm.allocBigInt(int64: 0) }
            if !p.isNegative && bitsU64 >= UInt64(p.limbs.count) * 64 { return bi }
            if bitsU64 > 1_000_000 {
                throw VMError.jsException("RangeError: BigInt size exceeds implementation limit")
            }
            let bits = Int(bitsU64)
            let words = (bits + 63) >> 6
            var tc = Self.toTwosComplement(p, wordCount: words)
            let remBits = bits & 63
            if remBits != 0 {
                tc[words - 1] &= (UInt64(1) << remBits) - 1
            }
            return try vm.allocBigIntParts(BigIntParts(isNegative: false, limbs: tc))
        }

        try defineMethod(bigIntCtor, "asIntN", length: 2) { vm, _, args in
            let mark = vm.tempRoots.count
            let biArgIdx = args.count > 1 ? vm.pushTempRoot(args[1]) : -1
            defer { vm.popTempRoots(to: mark) }
            let bitsU64 = try toBigIntBitsIndex(vm, args.count > 0 ? args[0] : .undefined)
            let bi = try vm.toBigIntThrowing(biArgIdx >= 0 ? vm.tempRoot(at: biArgIdx) : .undefined)
            guard let p = vm.readBigIntParts(bi) else { return try vm.allocBigInt(int64: 0) }
            if bitsU64 == 0 { return try vm.allocBigInt(int64: 0) }
            if bitsU64 > UInt64(p.limbs.count) * 64 { return bi }
            if bitsU64 > 1_000_000 {
                throw VMError.jsException("RangeError: BigInt size exceeds implementation limit")
            }
            let bits = Int(bitsU64)
            let words = (bits + 63) >> 6
            var tc = Self.toTwosComplement(p, wordCount: words)
            let remBits = bits & 63
            let signBit: Bool
            if remBits != 0 {
                signBit = (tc[words - 1] & (UInt64(1) << (remBits - 1))) != 0
                let mask = (UInt64(1) << remBits) - 1
                if signBit {
                    tc[words - 1] |= ~mask
                } else {
                    tc[words - 1] &= mask
                }
            } else {
                signBit = (tc[words - 1] >> 63) != 0
            }
            return try vm.allocBigIntParts(Self.fromTwosComplement(tc, isNegative: signBit))
        }

        let biProtoVal = JSValue.object(bigintProto)
        try defineBuiltin(biProtoVal, name: "constructor", value: bigIntCtor, attrs: .builtinMethod)
        try defineBuiltin(biProtoVal, name: JSVM.symToStringTag, value: try allocString("BigInt", oldGen: true), attrs: .builtinMeta)
        try defineMethod(biProtoVal, "valueOf", length: 0) { vm, thisVal, _ in
            if vm.isBigIntValue(thisVal) { return thisVal }
            if thisVal.isObject && vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                if vm.isBigIntValue(pv) { return pv }
            }
            throw VMError.jsException("TypeError: BigInt.prototype.valueOf requires a BigInt")
        }
        try defineMethod(biProtoVal, "toString", length: 0) { vm, thisVal, args in
            let bi: JSValue
            if vm.isBigIntValue(thisVal) {
                bi = thisVal
            } else if thisVal.isObject && vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                guard vm.isBigIntValue(pv) else {
                    throw VMError.jsException("TypeError: BigInt.prototype.toString requires a BigInt")
                }
                bi = pv
            } else {
                throw VMError.jsException("TypeError: BigInt.prototype.toString requires a BigInt")
            }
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
            return try vm.allocString(vm.bigIntToString(vm.tempRoot(at: mark), radix: radix))
        }
        try defineMethod(biProtoVal, "toLocaleString", length: 0) { vm, thisVal, args in
            let bi: JSValue
            if vm.isBigIntValue(thisVal) {
                bi = thisVal
            } else if thisVal.isObject && vm.hasOwnProperty(thisVal, key: JSVM.symPrim) {
                let pv = vm.getProperty(thisVal, atomId: vm.internAtom(JSVM.symPrim))
                guard vm.isBigIntValue(pv) else {
                    throw VMError.jsException("TypeError: BigInt.prototype.toLocaleString requires a BigInt")
                }
                bi = pv
            } else {
                throw VMError.jsException("TypeError: BigInt.prototype.toLocaleString requires a BigInt")
            }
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
            guard let first = args.first, let s = vm.readString(first) else {
                return try vm.allocBigInt(int64: 0)
            }
            return try vm.parseBigIntFromString(s)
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

    func installPromiseBuiltin() throws {
        // globalThis.queueMicrotask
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

        // Pre-interned internal box property atoms for fast Promise operations
        let atomS = internAtom("s")
        let atomV = internAtom("v")
        let atomF = internAtom("f")
        let atomR = internAtom("r")
        let atomChild = internAtom("c")
        let atomP = internAtom("p")
        let atomDone = internAtom("done")

        // Tiny pre-built bytecode module for zero-leak, nursery-allocated Promise helper closures.
        // Avoids per-promise pinRoot and registerNativeFunction leaks.
        let promiseHelperMod = BytecodeModule(
            functions: [
                // 0: resolve(v) -> uv[1](uv[0], 1, v)
                FunctionBytecode(
                    name: "",
                    numRegs: 5,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 2,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.asbx(CH_OP_LOAD_INT, a: 3, sbx: 1),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 1: reject(r) -> uv[1](uv[0], 2, r)
                FunctionBytecode(
                    name: "",
                    numRegs: 5,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 2,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.asbx(CH_OP_LOAD_INT, a: 3, sbx: 2),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 2: finallyFul(v) -> uv[0](); return v
                FunctionBytecode(
                    name: "",
                    numRegs: 2,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 1,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 0),
                        Insn.abc(CH_OP_RET, a: 0),
                    ],
                    consts: []
                ),
                // 3: finallyRej(e) -> uv[0](); throw e
                FunctionBytecode(
                    name: "",
                    numRegs: 2,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 1,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 0),
                        Insn.abc(CH_OP_THROW, a: 0),
                    ],
                    consts: []
                ),
                // 4: allItem(v) -> uv[2](uv[0], uv[1], v)
                FunctionBytecode(
                    name: "",
                    numRegs: 5,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 3,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 2),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 1),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 3),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 5: capExec(res, rej) -> uv[1](uv[0], res, rej)
                FunctionBytecode(
                    name: "",
                    numRegs: 6,
                    numParams: 2,
                    formalLength: 2,
                    isNonConstructor: true,
                    numUpvalues: 2,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 0),
                        Insn.abc(CH_OP_MOVE, a: 4, b: 0),
                        Insn.abc(CH_OP_MOVE, a: 5, b: 1),
                        Insn.abc(CH_OP_CALL, a: 2, b: 2, c: 3),
                        Insn.abc(CH_OP_RET, a: 2),
                    ],
                    consts: []
                ),
                // 6: item4(v) -> uv[3](uv[0], uv[1], uv[2], v)
                FunctionBytecode(
                    name: "",
                    numRegs: 6,
                    numParams: 1,
                    formalLength: 1,
                    isNonConstructor: true,
                    numUpvalues: 4,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 1, b: 3),
                        Insn.abc(CH_OP_GET_UPVAL, a: 2, b: 0),
                        Insn.abc(CH_OP_GET_UPVAL, a: 3, b: 1),
                        Insn.abc(CH_OP_GET_UPVAL, a: 4, b: 2),
                        Insn.abc(CH_OP_MOVE, a: 5, b: 0),
                        Insn.abc(CH_OP_CALL, a: 1, b: 1, c: 4),
                        Insn.abc(CH_OP_RET, a: 1),
                    ],
                    consts: []
                ),
                // 7: valueThunk() -> return uv[0]
                FunctionBytecode(
                    name: "",
                    numRegs: 1,
                    numParams: 0,
                    formalLength: 0,
                    isNonConstructor: true,
                    numUpvalues: 1,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 0, b: 0),
                        Insn.abc(CH_OP_RET, a: 0),
                    ],
                    consts: []
                ),
                // 8: thrower() -> throw uv[0]
                FunctionBytecode(
                    name: "",
                    numRegs: 1,
                    numParams: 0,
                    formalLength: 0,
                    isNonConstructor: true,
                    numUpvalues: 1,
                    numICs: 0,
                    code: [
                        Insn.abc(CH_OP_GET_UPVAL, a: 0, b: 0),
                        Insn.abc(CH_OP_THROW, a: 0),
                    ],
                    consts: []
                ),
            ],
            strings: [],
            atoms: [],
            entryFunctionId: 0
        )
        let loadedPromiseMod = try loadModule(promiseHelperMod, sourceURL: "<chamois:promise>")
        let resolveFnId = loadedPromiseMod.baseFnId + 0
        let rejectFnId = loadedPromiseMod.baseFnId + 1
        let allItemFnId = loadedPromiseMod.baseFnId + 4
        let capExecFnId = loadedPromiseMod.baseFnId + 5
        let item4FnId = loadedPromiseMod.baseFnId + 6
        let valueThunkFnId = loadedPromiseMod.baseFnId + 7
        let throwerFnId = loadedPromiseMod.baseFnId + 8

        func allocClosureWithUpvalues(_ vm: JSVM, fnId: UInt32, upvalues: [JSValue]) throws -> JSValue {
            let mark = vm.tempRoots.count
            var uvRoots: [Int] = []
            uvRoots.reserveCapacity(upvalues.count)
            for u in upvalues { uvRoots.append(vm.pushTempRoot(u)) }
            defer { vm.popTempRoots(to: mark) }
            let clVal = try vm.allocClosure(fnId: fnId)
            let clIdx = vm.pushTempRoot(clVal)
            vm.syncFromC()
            for (i, rIdx) in uvRoots.enumerated() {
                let sv = try vm.heap.packSmallValue(vm.tempRoot(at: rIdx), roots: vm)
                let curClPtr = vm.tempRoot(at: clIdx).asPtr!
                let slots = vm.heap.rawPtr(curClPtr)
                    .advanced(by: MemoryLayout<ChClosureCell>.stride)
                    .assumingMemoryBound(to: UInt32.self)
                slots[i] = sv.raw
                vm.heap.writeBarrier(container: curClPtr.raw, stored: sv)
            }
            vm.syncToC()
            return vm.tempRoot(at: clIdx)
        }

        // Pre-built shapes for fast zero-transition Promise / settle-box / reaction-record allocations
        let pS1 = shapes.transitionAdd(from: shapes.rootShapeId, atomId: stateAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let pS2 = shapes.transitionAdd(from: pS1, atomId: resultAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape
        let promiseShapeId = shapes.transitionAdd(from: pS2, atomId: reactionsAtom, inlineCap: ShapeTable.allInline, attrs: [.writable], unique: true).nextShape

        let bS1 = shapes.transitionAdd(from: shapes.rootShapeId, atomId: atomP, inlineCap: ShapeTable.allInline).nextShape
        let boxShapeId = shapes.transitionAdd(from: bS1, atomId: atomDone, inlineCap: ShapeTable.allInline).nextShape

        let recS1 = shapes.transitionAdd(from: shapes.rootShapeId, atomId: atomF, inlineCap: ShapeTable.allInline).nextShape
        let recS2 = shapes.transitionAdd(from: recS1, atomId: atomR, inlineCap: ShapeTable.allInline).nextShape
        let recShapeId = shapes.transitionAdd(from: recS2, atomId: atomChild, inlineCap: ShapeTable.allInline).nextShape

        let thenAtom = internAtom("then")

        @inline(__always)
        func readInlineSlot(_ vm: JSVM, _ objVal: JSValue, expectedShape: UInt32, slot: Int) -> JSValue? {
            guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return nil }
            let raw = vm.heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == expectedShape && slot < Int(hdr.aux) else { return nil }
            let sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[slot]
            return vm.heap.unpackSmallValue(SmallValue(raw: sv))
        }

        func writeInlineSlot(_ vm: JSVM, objRootIdx: Int, expectedShape: UInt32, slot: Int, value: JSValue) throws -> Bool {
            let cur = vm.tempRoot(at: objRootIdx)
            guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else { return false }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == expectedShape && slot < Int(hdr.aux) else { return false }
            vm.syncFromC()
            let sv = try vm.heap.packSmallValue(value, roots: vm)
            let movedPtr = vm.tempRoot(at: objRootIdx).asPtr!
            let raw = vm.heap.rawPtr(movedPtr)
            raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)[slot] = sv.raw
            vm.heap.writeBarrier(container: movedPtr.raw, stored: sv)
            vm.syncToC()
            return true
        }

        func allocClosure2(_ vm: JSVM, fnId: UInt32, uv0: JSValue, uv1: JSValue) throws -> JSValue {
            let mark = vm.tempRoots.count
            let u0Idx = vm.pushTempRoot(uv0)
            let u1Idx = vm.pushTempRoot(uv1)
            defer { vm.popTempRoots(to: mark) }
            let clVal = try vm.allocClosure(fnId: fnId)
            let clIdx = vm.pushTempRoot(clVal)
            vm.syncFromC()
            let sv0 = try vm.heap.packSmallValue(vm.tempRoot(at: u0Idx), roots: vm)
            let sv1 = try vm.heap.packSmallValue(vm.tempRoot(at: u1Idx), roots: vm)
            let curClPtr = vm.tempRoot(at: clIdx).asPtr!
            let slots = vm.heap.rawPtr(curClPtr)
                .advanced(by: MemoryLayout<ChClosureCell>.stride)
                .assumingMemoryBound(to: UInt32.self)
            slots[0] = sv0.raw
            slots[1] = sv1.raw
            vm.heap.writeBarrier(container: curClPtr.raw, stored: sv0)
            vm.heap.writeBarrier(container: curClPtr.raw, stored: sv1)
            vm.syncToC()
            return vm.tempRoot(at: clIdx)
        }

        // The Promise of the main realm can use the paths in C (Dispatch.c, "Promise reactions in C"),
        // which make and read the same objects.
        let isMainRealm = activeRealmId == 0
        var promiseCtorRoot: Int! = nil
        var realmPristinePromiseProtoShape: UInt32 = 0
        var realmPromiseProtoCtorSlot: UInt32 = .max
        var realmPromiseProtoThenSlot: UInt32 = .max
        var realmPristinePromiseCtorShape: UInt32 = 0
        var realmPromiseCtorSpeciesSlot: UInt32 = .max
        var realmPromiseCtorSpeciesGetterId: UInt32 = CH_NO_ACCESSOR_FN
        var defaultThenFnRoot: Int? = nil

        func readObjSlotRaw(_ vm: JSVM, objPtr: HeapPtr32, slot: UInt32) -> UInt32? {
            let raw = vm.heap.rawPtr(objPtr)
            let oc = raw.load(as: ChObjectCell.self)
            if slot < UInt32(oc.header.aux) {
                return raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
            }
            guard oc.overflow != 0 else { return nil }
            let ovfRaw = vm.heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            let ovfLen = ovfRaw.load(as: ChSmallValueArrayCell.self).len
            let oi = slot - UInt32(oc.header.aux)
            guard oi < ovfLen else { return nil }
            return ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + Int(oi) * 4).load(as: UInt32.self)
        }

        let constructorAtom = internAtom("constructor")
        let resolveAtom = internAtom("resolve")
        let speciesAtom = internAtom("\(JSVM.symPrefix)species")

        /// True when the slots that the fast paths read are the same in `shape`, the shape of Promise.prototype.
        /// A new property of the prototype does not change them. C then gets the new shape (main realm).
        // @ref LLP 0007#promise-jobs -- React Native adds a symbol to Promise.prototype in each app
        func keepsPrototypeSlots(_ vm: JSVM, _ shape: UInt32) -> Bool {
            guard isMainRealm else { return shape == realmPristinePromiseProtoShape }
            if shape == vm.pristinePromiseProtoShape { return true }
            guard !ShapeTable.isDictionary(shape),
                  vm.shapes.lookupSlot(shapeId: shape, atomId: constructorAtom) == realmPromiseProtoCtorSlot,
                  vm.shapes.lookupSlot(shapeId: shape, atomId: thenAtom) == realmPromiseProtoThenSlot else { return false }
            vm.pristinePromiseProtoShape = shape
            vm.statePtr.pointee.promiseProtoPristineShape = shape
            return true
        }

        /// The same for the properties of the function Promise.
        func keepsConstructorSlots(_ vm: JSVM, _ shape: UInt32) -> Bool {
            guard isMainRealm else { return shape == realmPristinePromiseCtorShape }
            if shape == vm.pristinePromiseCtorShape { return true }
            guard !ShapeTable.isDictionary(shape),
                  vm.shapes.lookupSlot(shapeId: shape, atomId: resolveAtom) == vm.pristinePromiseCtorResolveSlot,
                  vm.shapes.lookupSlot(shapeId: shape, atomId: speciesAtom) == realmPromiseCtorSpeciesSlot else { return false }
            vm.pristinePromiseCtorShape = shape
            vm.cStateDirty = true
            return true
        }

        func isPristineIntrinsicPromise(_ vm: JSVM, _ val: JSValue, defaultCtor: JSValue) -> Bool {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
            let oc = vm.heap.rawPtr(ptr).load(as: ChObjectCell.self)
            guard UInt32(oc.header.kind) == CH_CELL_OBJECT,
                  oc.header.extra == promiseShapeId,
                  oc.proto == vm.promiseProto.raw,
                  !vm.promiseProto.isNull,
                  realmPristinePromiseProtoShape != 0,
                  realmPromiseProtoCtorSlot != .max else { return false }
            let ppRaw = vm.heap.rawPtr(vm.promiseProto)
            let ppHdr = ppRaw.load(as: ChCellHeader.self)
            guard keepsPrototypeSlots(vm, ppHdr.extra),
                  let ctorSv = readObjSlotRaw(vm, objPtr: vm.promiseProto, slot: realmPromiseProtoCtorSlot) else { return false }
            return vm.heap.unpackSmallValue(SmallValue(raw: ctorSv)) == defaultCtor
        }

        func isPristinePromiseWithDefaultThen(_ vm: JSVM, _ val: JSValue, defaultCtor: JSValue) -> Bool {
            guard isPristineIntrinsicPromise(vm, val, defaultCtor: defaultCtor),
                  let thenRoot = defaultThenFnRoot,
                  realmPromiseProtoThenSlot != .max,
                  realmPristinePromiseCtorShape != 0,
                  realmPromiseCtorSpeciesSlot != .max,
                  realmPromiseCtorSpeciesGetterId != CH_NO_ACCESSOR_FN,
                  let thenSv = readObjSlotRaw(vm, objPtr: vm.promiseProto, slot: realmPromiseProtoThenSlot),
                  vm.heap.unpackSmallValue(SmallValue(raw: thenSv)) == vm.getOldIntrinsicRoot(thenRoot),
                  let ctorPtr = defaultCtor.asPtr, !ctorPtr.isNull else { return false }
            let nf = vm.heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
            guard nf.hostId != 0 else { return false }
            let propsPtr = HeapPtr32(unchecked: nf.hostId)
            let propsHdr = vm.heap.rawPtr(propsPtr).load(as: ChCellHeader.self)
            guard keepsConstructorSlots(vm, propsHdr.extra),
                  let spSv = readObjSlotRaw(vm, objPtr: propsPtr, slot: realmPromiseCtorSpeciesSlot),
                  (spSv & CH_STAG_MASK) == CH_STAG_OBJECT else { return false }
            let accOff = spSv & ~UInt32(7)
            guard accOff != 0 else { return false }
            let acc = vm.heap.rawPtr(HeapPtr32(unchecked: accOff)).load(as: ChAccessorCell.self)
            return UInt32(acc.header.kind) == CH_CELL_ACCESSOR &&
                (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 &&
                acc.getterFnId == realmPromiseCtorSpeciesGetterId
        }

        // Promise states: 0 = pending, 1 = fulfilled, 2 = rejected (reactions lazily allocated on pending .then)
        func allocPromiseObject(_ vm: JSVM, proto: HeapPtr32? = nil) throws -> JSValue {
            let p = try vm.allocObjectCell(inlineCap: 4, proto: proto ?? vm.promiseProto)
            let raw = vm.heap.rawPtr(p)
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = promiseShapeId
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = SmallValue.smi(0)!.raw
            slots[1] = CH_SV_UNDEFINED
            slots[2] = CH_SV_UNDEFINED
            return .object(p)
        }

        // Fixed VM-scoped pinned root IDs
        // @ref LLP 0006#stateless-snapshot-keys-and-module-namespaces -- no `HostRoot` here: forks and restored VMs use the same closures
        var settleBoxRoot: Int! = nil
        var reactionRunnerRoot: Int! = nil
        var thenableRunnerRoot: Int! = nil
        let atomCapRes = internAtom("\(JSVM.internalPrefix)capRes")
        let atomCapRej = internAtom("\(JSVM.internalPrefix)capRej")

        func reactionSlot(_ vm: JSVM, _ rec: JSValue, _ slot: Int, _ atomId: UInt32) -> JSValue {
            readInlineSlot(vm, rec, expectedShape: recShapeId, slot: slot) ?? vm.getProperty(rec, atomId: atomId)
        }

        /// Queues the job for the reaction `rec` of a promise that has the state `state` (1 or 2) and the
        /// result `result`. A reaction is a closure of `await`, or a record {onFulfilled, onRejected, child}.
        // @ref LLP 0007#promise-jobs -- the record itself is the job in the main realm
        func queueReaction(_ vm: JSVM, rec: JSValue, state: Int, result: JSValue) throws {
            let rejectedFlag = state == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
            if rec.isClosure {
                vm.queueMicrotaskWithFlags(rec, arg0: result, swallowJSException: true, flags: rejectedFlag)
                return
            }
            if reactionSlot(vm, rec, 2, atomChild).isUndefined {
                let handler = state == 1 ? reactionSlot(vm, rec, 0, atomF) : reactionSlot(vm, rec, 1, atomR)
                if vm.isCallable(handler) {
                    vm.queueMicrotask(handler, arg0: result, swallowJSException: true)
                }
                return
            }
            if isMainRealm {
                vm.queueMicrotaskWithFlags(rec, arg0: result, flags: CH_MICROTASK_FLAG_REACTION | rejectedFlag)
                return
            }
            // A function of the realm runs the job, so that the job sees the built-in objects of the realm.
            let recIdx = vm.pushTempRoot(rec)
            let resIdx = vm.pushTempRoot(result)
            defer { vm.popTempRoots(to: recIdx) }
            let jobBox = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let boxIdx = vm.pushTempRoot(.object(jobBox))
            try vm.defineOwnProperty(vm.tempRoot(at: boxIdx), atomId: atomS, value: .number(Double(state)), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: boxIdx), atomId: atomV, value: vm.tempRoot(at: resIdx), attrs: .defaultData)
            try vm.defineOwnProperty(vm.tempRoot(at: boxIdx), atomId: atomR, value: vm.tempRoot(at: recIdx), attrs: .defaultData)
            vm.queueMicrotask(vm.getOldIntrinsicRoot(reactionRunnerRoot), arg0: vm.tempRoot(at: boxIdx))
        }

        func isSingleReactionRecord(_ vm: JSVM, _ val: JSValue) -> Bool {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            return UInt32(hdr.kind) == CH_CELL_OBJECT && hdr.extra == recShapeId
        }

        func appendReaction(_ vm: JSVM, promiseIdx: Int, recIdx: Int) throws {
            let rx = readInlineSlot(vm, vm.tempRoot(at: promiseIdx), expectedShape: promiseShapeId, slot: 2)
                ?? vm.getProperty(vm.tempRoot(at: promiseIdx), atomId: reactionsAtom)
            if rx.isUndefined {
                if !(try writeInlineSlot(vm, objRootIdx: promiseIdx, expectedShape: promiseShapeId, slot: 2, value: vm.tempRoot(at: recIdx))) {
                    try vm.defineOwnProperty(vm.tempRoot(at: promiseIdx), atomId: reactionsAtom, value: vm.tempRoot(at: recIdx), attrs: [.writable])
                }
                return
            }
            if rx.isClosure || isSingleReactionRecord(vm, rx) {
                let oldIdx = vm.pushTempRoot(rx)
                let arr = try vm.allocArray(capacity: 2, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let arrIdx = vm.pushTempRoot(arr)
                defer { vm.popTempRoots(to: oldIdx) }
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: oldIdx))
                try vm.arrayPush(arrayVal: vm.tempRoot(at: arrIdx), element: vm.tempRoot(at: recIdx))
                if !(try writeInlineSlot(vm, objRootIdx: promiseIdx, expectedShape: promiseShapeId, slot: 2, value: vm.tempRoot(at: arrIdx))) {
                    try vm.defineOwnProperty(vm.tempRoot(at: promiseIdx), atomId: reactionsAtom, value: vm.tempRoot(at: arrIdx), attrs: [.writable])
                }
                return
            }
            let rxIdx = vm.pushTempRoot(rx)
            defer { vm.popTempRoots(to: rxIdx) }
            try vm.arrayPush(arrayVal: vm.tempRoot(at: rxIdx), element: vm.tempRoot(at: recIdx))
        }

        /// New functions `resolve` and `reject` for the pending promise.
        func makeResolveRejectPair(_ vm: JSVM, promise: JSValue) throws -> (JSValue, JSValue) {
            let mark = vm.pushTempRoot(promise)
            defer { vm.popTempRoots(to: mark) }
            return try makeResolveRejectPair(vm, boxIdx: try allocPromiseBox(vm, promiseIdx: mark, inlineCap: 2))
        }

        /// Pushes a new {promise, done} box as a temp root. The state of a combinator is such a box with more slots.
        func allocPromiseBox(_ vm: JSVM, promiseIdx: Int, inlineCap: UInt16) throws -> Int {
            let boxPtr = try vm.allocObjectCell(inlineCap: inlineCap, proto: .null)
            let boxIdx = vm.pushTempRoot(.object(boxPtr))
            vm.syncFromC()
            let svP = try vm.heap.packSmallValue(vm.tempRoot(at: promiseIdx), roots: vm)
            let curBoxPtr = vm.tempRoot(at: boxIdx).asPtr!
            let raw = vm.heap.rawPtr(curBoxPtr)
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = boxShapeId
            let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = svP.raw
            slots[1] = CH_SV_FALSE
            vm.heap.writeBarrier(container: curBoxPtr.raw, stored: svP)
            vm.syncToC()
            return boxIdx
        }

        func makeResolveRejectPair(_ vm: JSVM, boxIdx: Int) throws -> (JSValue, JSValue) {
            let resFn = try allocClosure2(vm, fnId: resolveFnId, uv0: vm.tempRoot(at: boxIdx), uv1: vm.getOldIntrinsicRoot(settleBoxRoot))
            let rIdx = vm.pushTempRoot(resFn)
            defer { vm.popTempRoots(to: rIdx) }
            let rejFn = try allocClosure2(vm, fnId: rejectFnId, uv0: vm.tempRoot(at: boxIdx), uv1: vm.getOldIntrinsicRoot(settleBoxRoot))
            if isMainRealm, vm.statePtr.pointee.promiseResolveFnId == 0 {
                // ch_promise_construct makes copies of these closures.
                let res = vm.heap.rawPtr(vm.tempRoot(at: rIdx).asPtr!).load(as: ChCellHeader.self)
                let rej = vm.heap.rawPtr(rejFn.asPtr!).load(as: ChCellHeader.self)
                vm.statePtr.pointee.promiseResolveFnId = res.extra &+ 1
                vm.statePtr.pointee.promiseRejectFnId = rej.extra &+ 1
                vm.statePtr.pointee.promiseResolveFlags = UInt32(res.flags) & UInt32(CH_FLAG_NON_CTOR)
            }
            return (vm.tempRoot(at: rIdx), rejFn)
        }

        /// The mark of a rejected promise without a handler that the host tracks, in the slot `reactions`: `true`, or
        /// `false` after the report to `uncaughtErrorHandler`. `nil` for all other settled promises.
        // @ref LLP 0007#promise-rejections -- the code in C reads the same mark
        func unhandledMark(_ vm: JSVM, _ promise: JSValue) -> Bool? {
            (readInlineSlot(vm, promise, expectedShape: promiseShapeId, slot: 2) ?? vm.getProperty(promise, atomId: reactionsAtom)).asBool
        }

        func setUnhandledMark(_ vm: JSVM, promiseIdx: Int, _ value: JSValue) throws {
            if !(try writeInlineSlot(vm, objRootIdx: promiseIdx, expectedShape: promiseShapeId, slot: 2, value: value)) {
                try vm.defineOwnProperty(vm.tempRoot(at: promiseIdx), atomId: reactionsAtom, value: value, attrs: [.writable])
            }
        }

        /// The rejected promise at `promiseIdx` gets a handler.
        func trackHandler(_ vm: JSVM, promiseIdx: Int) throws {
            guard let mark = unhandledMark(vm, vm.tempRoot(at: promiseIdx)) else { return }
            try setUnhandledMark(vm, promiseIdx: promiseIdx, .undefined)
            if !mark, vm.uncaughtErrorHandler != nil { vm.lateHandledPromises.append(vm.tempRoot(at: promiseIdx)) }
            try vm.callPromiseRejectionHook(.promiseHandleHook, args: promiseIdx)
        }

        func settlePromise(_ vm: JSVM, promise: JSValue, newState: Int, value: JSValue) throws {
            let mark = vm.pushTempRoot(promise)
            let valIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: mark) }

            let curStateVal = readInlineSlot(vm, vm.tempRoot(at: mark), expectedShape: promiseShapeId, slot: 0)
                ?? vm.getProperty(vm.tempRoot(at: mark), atomId: stateAtom)
            if (curStateVal.asNumber ?? 0) != 0 { return }

            // Handle thenable resolution when fulfilling with an object/function
            if newState == 1 {
                let curVal = vm.tempRoot(at: valIdx)
                if curVal == vm.tempRoot(at: mark) {
                    let err = try vm.makeError(name: "TypeError", message: "Chaining cycle detected for promise")
                    try settlePromise(vm, promise: vm.tempRoot(at: mark), newState: 2, value: err)
                    return
                }
                if isMainRealm, isPristinePromiseWithDefaultThen(vm, curVal, defaultCtor: vm.getOldIntrinsicRoot(promiseCtorRoot)) {
                    vm.queueMicrotaskWithFlags(vm.tempRoot(at: mark), arg0: curVal, flags: CH_MICROTASK_FLAG_ADOPT)
                    return
                }
                if curVal.isObject || curVal.isClosure {
                    var skipThenLookup = false
                    if curVal.isObject, let ptr = curVal.asPtr, !ptr.isNull, let buf = vm.statePtr.pointee.absentCache {
                        let oc = vm.heap.rawPtr(ptr).load(as: ChObjectCell.self)
                        if UInt32(oc.header.kind) == CH_CELL_OBJECT,
                           (oc.header.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
                           oc.proto != 0 {
                            let idx = Int((((oc.header.extra &* 2_654_435_761) ^ (thenAtom &* 2_246_822_519)) >> 23) & (CH_ABSENT_CACHE_SIZE - 1))
                            let e = buf[idx]
                            if e.shapeId == oc.header.extra && e.atomId == thenAtom && e.protoOff == oc.proto && e.epoch == vm.statePtr.pointee.picEpoch {
                                let po = vm.heap.rawPtr(HeapPtr32(unchecked: oc.proto)).load(as: ChObjectCell.self)
                                if UInt32(po.header.kind) == CH_CELL_OBJECT && po.header.extra == e.protoShape {
                                    skipThenLookup = true
                                }
                            }
                        }
                    }
                    if !skipThenLookup {
                        let (okThen, thenVal) = vm.getPropertyPreservingException(curVal, atomId: thenAtom)
                        if !okThen {
                            try settlePromise(vm, promise: vm.tempRoot(at: mark), newState: 2, value: thenVal)
                            return
                        }
                        if vm.isCallable(thenVal) {
                            // ES 27.2.1.3.2 step 12: Enqueue NewPromiseResolveThenableJob microtask
                            let thenIdx = vm.pushTempRoot(thenVal)
                            let jobPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
                            let jobIdx = vm.pushTempRoot(.object(jobPtr))
                            try vm.defineOwnProperty(vm.tempRoot(at: jobIdx), atomId: atomP, value: vm.tempRoot(at: mark), attrs: .defaultData)
                            try vm.defineOwnProperty(vm.tempRoot(at: jobIdx), atomId: atomV, value: vm.tempRoot(at: valIdx), attrs: .defaultData)
                            try vm.defineOwnProperty(vm.tempRoot(at: jobIdx), atomId: atomF, value: vm.tempRoot(at: thenIdx), attrs: .defaultData)
                            vm.queueMicrotask(vm.getOldIntrinsicRoot(thenableRunnerRoot), arg0: vm.tempRoot(at: jobIdx))
                            return
                        }
                        if thenVal.isUndefined, curVal.isObject, let ptr = curVal.asPtr, !ptr.isNull {
                            let oc = vm.heap.rawPtr(ptr).load(as: ChObjectCell.self)
                            if UInt32(oc.header.kind) == CH_CELL_OBJECT,
                               (oc.header.flags & UInt8(CH_FLAG_ARGUMENTS | CH_FLAG_NATIVE_STATE)) == 0,
                               oc.proto != 0,
                               !vm.shapes.hasLazyProps(oc.header.extra),
                               vm.shapes.lookupSlot(shapeId: oc.header.extra, atomId: thenAtom) == nil {
                                _ = vm.recordProtoAbsentPIC(ic: nil, receiverShape: oc.header.extra, proto: oc.proto, atomId: thenAtom)
                            } else if UInt32(oc.header.kind) == CH_CELL_ARRAY, !vm.arrayProto.isNull {
                                // ch_interp_then_is_absent: arrays use the entry of Array.prototype.
                                let ap = vm.heap.rawPtr(vm.arrayProto).load(as: ChObjectCell.self)
                                if UInt32(ap.header.kind) == CH_CELL_OBJECT, ap.proto != 0,
                                   !vm.shapes.hasLazyProps(ap.header.extra),
                                   vm.shapes.lookupSlot(shapeId: ap.header.extra, atomId: thenAtom) == nil {
                                    _ = vm.recordProtoAbsentPIC(ic: nil, receiverShape: ap.header.extra, proto: ap.proto, atomId: thenAtom)
                                }
                            }
                        }
                    }
                }
            }

            let reactions: JSValue
            if try writeInlineSlot(vm, objRootIdx: mark, expectedShape: promiseShapeId, slot: 0, value: .number(Double(newState))) {
                _ = try writeInlineSlot(vm, objRootIdx: mark, expectedShape: promiseShapeId, slot: 1, value: vm.tempRoot(at: valIdx))
                reactions = readInlineSlot(vm, vm.tempRoot(at: mark), expectedShape: promiseShapeId, slot: 2) ?? .undefined
                if !reactions.isUndefined {
                    _ = try writeInlineSlot(vm, objRootIdx: mark, expectedShape: promiseShapeId, slot: 2, value: .undefined)
                }
            } else {
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: stateAtom, value: .number(Double(newState)), attrs: [.writable])
                try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: resultAtom, value: vm.tempRoot(at: valIdx), attrs: [.writable])
                reactions = vm.getProperty(vm.tempRoot(at: mark), atomId: reactionsAtom)
                if !reactions.isUndefined {
                    try vm.defineOwnProperty(vm.tempRoot(at: mark), atomId: reactionsAtom, value: .undefined, attrs: [.writable])
                }
            }

            if reactions.isUndefined {
                if newState == 2, vm.tracksPromiseRejections {
                    try setUnhandledMark(vm, promiseIdx: mark, .bool(true))
                    vm.addRejectedPromise(at: mark)
                    try vm.callPromiseRejectionHook(.promiseRejectHook, args: mark, valIdx)
                }
                return
            }
            let rxIdx = vm.pushTempRoot(reactions)
            if reactions.isClosure || isSingleReactionRecord(vm, reactions) {
                try queueReaction(vm, rec: reactions, state: newState, result: vm.tempRoot(at: valIdx))
                return
            }
            for i in 0..<vm.getArrayLikeLength(reactions) {
                let rec = vm.getIndexedElement(vm.tempRoot(at: rxIdx), index: i)
                try queueReaction(vm, rec: rec, state: newState, result: vm.tempRoot(at: valIdx))
            }
        }

        /// Does what `resolve(value)` (`state` 1) or `reject(value)` (`state` 2) does: settles the promise of the box, if
        /// nobody called one of the two functions before.
        func settleBox(_ vm: JSVM, boxIdx: Int, state: Int, valueIdx: Int) throws {
            guard readInlineSlot(vm, vm.tempRoot(at: boxIdx), expectedShape: boxShapeId, slot: 1) == .bool(false) else { return }
            let pIdx = vm.pushTempRoot(readInlineSlot(vm, vm.tempRoot(at: boxIdx), expectedShape: boxShapeId, slot: 0) ?? .undefined)
            defer { vm.popTempRoots(to: pIdx) }
            _ = try writeInlineSlot(vm, objRootIdx: boxIdx, expectedShape: boxShapeId, slot: 0, value: .undefined)
            _ = try writeInlineSlot(vm, objRootIdx: boxIdx, expectedShape: boxShapeId, slot: 1, value: .bool(true))
            try settlePromise(vm, promise: vm.tempRoot(at: pIdx), newState: state, value: vm.tempRoot(at: valueIdx))
        }

        // The native function behind the functions `resolve` and `reject`
        let settleBoxNative = try registerNativeFunction({ vm2, _, args in
            guard args.count >= 2 else { return .undefined }
            let b = args[0]
            let st = Int(args[1].asNumber ?? 1)
            let v = args.count > 2 ? args[2] : .undefined
            let mark = vm2.pushTempRoot(b)
            let valIdx = vm2.pushTempRoot(v)
            defer { vm2.popTempRoots(to: mark) }
            try settleBox(vm2, boxIdx: mark, state: st, valueIdx: valIdx)
            return .undefined
        }, name: "", length: 3)
        settleBoxRoot = pinOldIntrinsicRoot(settleBoxNative)
        if isMainRealm { setNativeFastKind(settleBoxNative, CH_NATIVE_FAST_PROMISE_SETTLE) }

        /// PromiseReactionJob: runs the handler of the reaction record `rec` for the state `state` and settles
        /// the derived promise.
        func runReaction(_ vm: JSVM, rec: JSValue, state: Int, value: JSValue) throws {
            let mark = vm.pushTempRoot(rec)
            let valIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: mark) }
            if let index = readInlineSlot(vm, rec, expectedShape: recShapeId, slot: 3)?.asNumber {
                let boxIdx = vm.pushTempRoot(reactionSlot(vm, rec, 2, atomChild))
                try combinatorStep(vm, boxIdx: boxIdx, index: Int(index), state: state, valueIdx: valIdx)
                return
            }
            let handler = state == 1 ? reactionSlot(vm, rec, 0, atomF) : reactionSlot(vm, rec, 1, atomR)
            let childIdx = vm.pushTempRoot(reactionSlot(vm, rec, 2, atomChild))
            var outState = state
            var outIdx = valIdx
            if vm.isCallable(handler) {
                let (ok, out) = vm.callPreservingException(handler, thisVal: .undefined, args: [vm.tempRoot(at: valIdx)])
                outState = ok ? 1 : 2
                outIdx = vm.pushTempRoot(out)
            }
            if isNativePromise(vm, vm.tempRoot(at: childIdx)) {
                try settlePromise(vm, promise: vm.tempRoot(at: childIdx), newState: outState, value: vm.tempRoot(at: outIdx))
                return
            }
            // Custom PromiseCapability record { __ch_capRes, __ch_capRej }
            let cb = vm.getProperty(vm.tempRoot(at: childIdx), atomId: outState == 1 ? atomCapRes : atomCapRej)
            if vm.isCallable(cb) {
                _ = try vm.call(cb, thisVal: .undefined, args: [vm.tempRoot(at: outIdx)])
            }
        }

        // Single VM-scoped reaction microtask runner for the other realms (see queueReaction)
        let reactionRunnerNative = try registerNativeFunction({ vm, _, args in
            guard let box = args.first else { return .undefined }
            let mark = vm.pushTempRoot(box)
            defer { vm.popTempRoots(to: mark) }
            let state = Int(vm.getProperty(box, atomId: atomS).asNumber ?? 0)
            let value = vm.getProperty(vm.tempRoot(at: mark), atomId: atomV)
            try runReaction(vm, rec: vm.getProperty(vm.tempRoot(at: mark), atomId: atomR), state: state, value: value)
            return .undefined
        }, name: "", length: 1)
        reactionRunnerRoot = pinOldIntrinsicRoot(reactionRunnerNative)

        /// thenable.then(resolve, reject) with new functions that settle the promise at `promiseIdx`.
        func callThen(_ vm: JSVM, then: JSValue, thenableIdx: Int, promiseIdx: Int) throws {
            let fIdx = vm.pushTempRoot(then)
            defer { vm.popTempRoots(to: fIdx) }
            let (resFn, rejFn) = try makeResolveRejectPair(vm, promise: vm.tempRoot(at: promiseIdx))
            let r1 = vm.pushTempRoot(resFn)
            let r2 = vm.pushTempRoot(rejFn)
            let (okCall, callErr) = vm.callPreservingException(
                vm.tempRoot(at: fIdx),
                thisVal: vm.tempRoot(at: thenableIdx),
                args: [vm.tempRoot(at: r1), vm.tempRoot(at: r2)]
            )
            if !okCall {
                let errIdx = vm.pushTempRoot(callErr)
                _ = try vm.call(vm.tempRoot(at: r2), thisVal: .undefined, args: [vm.tempRoot(at: errIdx)])
            }
        }

        // Single VM-scoped NewPromiseResolveThenableJob microtask runner
        let thenableRunnerNative = try registerNativeFunction({ vm, _, args in
            guard let box = args.first else { return .undefined }
            let mark = vm.pushTempRoot(box)
            defer { vm.popTempRoots(to: mark) }
            let b = vm.tempRoot(at: mark)
            let p = vm.getProperty(b, atomId: atomP)
            let thenable = vm.getProperty(b, atomId: atomV)
            let thenFn = vm.getProperty(b, atomId: atomF)
            let pIdx = vm.pushTempRoot(p)
            let tIdx = vm.pushTempRoot(thenable)
            try callThen(vm, then: thenFn, thenableIdx: tIdx, promiseIdx: pIdx)
            return .undefined
        }, name: "", length: 1)
        thenableRunnerRoot = pinOldIntrinsicRoot(thenableRunnerNative)

        // Single VM-scoped NewPromiseCapability executor callback
        let atomCalled = internAtom("\(JSVM.internalPrefix)called")
        let capExecNative = try registerNativeFunction({ vm2, _, args in
            guard args.count >= 1 else { return .undefined }
            let box = args[0]
            let resArg = args.count > 1 ? args[1] : .undefined
            let rejArg = args.count > 2 ? args[2] : .undefined
            let mark = vm2.pushTempRoot(box)
            let r1 = vm2.pushTempRoot(resArg)
            let r2 = vm2.pushTempRoot(rejArg)
            defer { vm2.popTempRoots(to: mark) }
            let existingRes = vm2.getProperty(vm2.tempRoot(at: mark), atomId: atomCapRes)
            let existingRej = vm2.getProperty(vm2.tempRoot(at: mark), atomId: atomCapRej)
            if !existingRes.isUndefined || !existingRej.isUndefined {
                throw VMError.jsException("TypeError: Promise resolve or reject function already set")
            }
            try vm2.setProperty(vm2.tempRoot(at: mark), atomId: atomCapRes, value: vm2.tempRoot(at: r1))
            try vm2.setProperty(vm2.tempRoot(at: mark), atomId: atomCapRej, value: vm2.tempRoot(at: r2))
            return .undefined
        }, name: "", length: 2)
        let capExecRoot = pinOldIntrinsicRoot(capExecNative)

        func isNativePromise(_ vm: JSVM, _ val: JSValue) -> Bool {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
            let hdr = vm.heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT else { return false }
            return hdr.extra == promiseShapeId || vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: stateAtom) != nil
        }

        func captureThrownJSValue(_ vm: JSVM, _ error: Error) -> JSValue {
            if vm.hasPendingJSException {
                vm.hasPendingJSException = false
                return JSValue(raw: vm.statePtr.pointee.exception)
            }
            if case VMError.jsException(let msg) = error,
               let errObj = try? vm.makeErrorFromExceptionMessage(msg) {
                return errObj
            }
            return (try? vm.allocString(String(describing: error))) ?? .undefined
        }

        func buildKeyedCombinatorResult(_ vm2: JSVM, keysArr: JSValue, valsArr: JSValue) throws -> JSValue {
            let mark = vm2.pushTempRoot(keysArr)
            let vIdx = vm2.pushTempRoot(valsArr)
            defer { vm2.popTempRoots(to: mark) }
            let count = vm2.getArrayLikeLength(vm2.tempRoot(at: mark))
            let objPtr = try vm2.allocObjectCell(inlineCap: UInt16(min(max(count, 4), 16)), proto: .null)
            let objIdx = vm2.pushTempRoot(.object(objPtr))
            for i in 0..<count {
                let kVal = vm2.getIndexedElement(vm2.tempRoot(at: mark), index: i)
                let val = vm2.getIndexedElement(vm2.tempRoot(at: vIdx), index: i)
                let valRoot = vm2.pushTempRoot(val)
                let keyStr = try vm2.toPropertyKey(kVal)
                try vm2.defineOwnProperty(
                    vm2.tempRoot(at: objIdx),
                    atomId: vm2.internAtom(keyStr),
                    value: vm2.tempRoot(at: valRoot),
                    attrs: .defaultData
                )
                vm2.popTempRoots(to: valRoot)
            }
            return vm2.tempRoot(at: objIdx)
        }

        // MARK: Promise.all, allSettled, any, race, allKeyed, and allSettledKeyed
        // @ref LLP 0007#promise-combinators -- C (ch_interp_promise_combinator) uses the same objects

        func combSlot(_ vm: JSVM, boxIdx: Int, _ slot: UInt32) -> JSValue {
            readInlineSlot(vm, vm.tempRoot(at: boxIdx), expectedShape: boxShapeId, slot: Int(slot)) ?? .undefined
        }

        func setCombSlot(_ vm: JSVM, boxIdx: Int, _ slot: UInt32, _ value: JSValue) throws {
            _ = try writeInlineSlot(vm, objRootIdx: boxIdx, expectedShape: boxShapeId, slot: Int(slot), value: value)
        }

        /// The new element {status, value} or {status, reason} of `allSettled`. The first ones are the models for C.
        func settledEntry(_ vm: JSVM, state: Int, valueIdx: Int) throws -> JSValue {
            func make(_ value: JSValue, oldGen: Bool) throws -> JSValue {
                let valIdx = vm.pushTempRoot(value)
                defer { vm.popTempRoots(to: valIdx) }
                let entryIdx = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto, oldGen: oldGen)))
                let status = try vm.allocString(state == 1 ? "fulfilled" : "rejected", oldGen: oldGen)
                try vm.defineOwnProperty(vm.tempRoot(at: entryIdx), atomId: vm.internAtom("status"), value: status, attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: entryIdx), atomId: vm.internAtom(state == 1 ? "value" : "reason"),
                    value: vm.tempRoot(at: valIdx), attrs: .defaultData)
                return vm.tempRoot(at: entryIdx)
            }
            if isMainRealm, (state == 1 ? vm.promiseSettledEntries.0 : vm.promiseSettledEntries.1).isUndefined {
                let model = try make(.undefined, oldGen: true)
                if state == 1 { vm.promiseSettledEntries.0 = model } else { vm.promiseSettledEntries.1 = model }
                vm.cStateDirty = true
            }
            return try make(vm.tempRoot(at: valueIdx), oldGen: false)
        }

        /// The element `index` of the combinator has the state `state` and the result at `valueIdx`.
        func combinatorStep(_ vm: JSVM, boxIdx: Int, index: Int, state: Int, valueIdx: Int) throws {
            guard combSlot(vm, boxIdx: boxIdx, CH_COMB_DONE) != .bool(true) else { return }
            let kind = UInt32(combSlot(vm, boxIdx: boxIdx, CH_COMB_KIND).asNumber ?? 0)
            let decides = switch kind {
            case CH_COMB_KIND_ALL, CH_COMB_KIND_ALL_KEYED: state == 2
            case CH_COMB_KIND_ANY: state == 1
            case CH_COMB_KIND_RACE: true
            default: false
            }
            if decides {
                try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_VALUES, .undefined)
                try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_KEYS, .undefined)
                try settleBox(vm, boxIdx: boxIdx, state: state, valueIdx: valueIdx)
                return
            }
            let mark = vm.tempRoots.count
            defer { vm.popTempRoots(to: mark) }
            let isSettled = kind == CH_COMB_KIND_ALL_SETTLED || kind == CH_COMB_KIND_ALL_SETTLED_KEYED
            let storedIdx = isSettled ? vm.pushTempRoot(try settledEntry(vm, state: state, valueIdx: valueIdx)) : valueIdx
            vm.syncFromC()
            let sv = try vm.heap.packSmallValue(vm.tempRoot(at: storedIdx), roots: vm)
            if let values = combSlot(vm, boxIdx: boxIdx, CH_COMB_VALUES).asPtr, !values.isNull {
                let storage = HeapPtr32(unchecked: vm.heap.rawPtr(values).load(as: ChArrayCell.self).storage)
                let raw = vm.heap.rawPtr(storage)
                if index < Int(raw.load(as: ChSmallValueArrayCell.self).len) {
                    raw.storeBytes(of: sv.raw, toByteOffset: MemoryLayout<ChSmallValueArrayCell>.stride + index * 4, as: UInt32.self)
                    vm.heap.writeBarrier(container: storage.raw, stored: sv)
                }
            }
            vm.syncToC()
            try countCombinatorElement(vm, boxIdx: boxIdx, kind: kind)
        }

        /// One element less has no result. After the last one, the promise of the combinator gets its result.
        func countCombinatorElement(_ vm: JSVM, boxIdx: Int, kind: UInt32) throws {
            let remaining = (combSlot(vm, boxIdx: boxIdx, CH_COMB_REMAINING).asNumber ?? 1) - 1
            try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_REMAINING, .number(remaining))
            guard remaining == 0 else { return }
            let valuesIdx = vm.pushTempRoot(combSlot(vm, boxIdx: boxIdx, CH_COMB_VALUES))
            defer { vm.popTempRoots(to: valuesIdx) }
            let keysIdx = vm.pushTempRoot(combSlot(vm, boxIdx: boxIdx, CH_COMB_KEYS))
            try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_VALUES, .undefined)
            try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_KEYS, .undefined)
            var resultIdx = valuesIdx
            if kind == CH_COMB_KIND_ANY {
                resultIdx = vm.pushTempRoot(try vm.makeError(name: "AggregateError", message: "All promises were rejected"))
                try vm.defineOwnProperty(vm.tempRoot(at: resultIdx), atomId: vm.internAtom("errors"),
                    value: vm.tempRoot(at: valuesIdx), attrs: .builtinMethod)
            } else if kind == CH_COMB_KIND_ALL_KEYED || kind == CH_COMB_KIND_ALL_SETTLED_KEYED {
                resultIdx = vm.pushTempRoot(try buildKeyedCombinatorResult(vm, keysArr: vm.tempRoot(at: keysIdx), valsArr: vm.tempRoot(at: valuesIdx)))
            }
            let finish = combSlot(vm, boxIdx: boxIdx, CH_COMB_FINISH)
            if finish.isUndefined {
                try settleBox(vm, boxIdx: boxIdx, state: kind == CH_COMB_KIND_ANY ? 2 : 1, valueIdx: resultIdx)
            } else {
                _ = try vm.call(finish, thisVal: .undefined, args: [vm.tempRoot(at: resultIdx)])
            }
        }

        // The native function behind the functions that a method `then` gets from a combinator, for promises that a
        // reaction record cannot represent. Args: (state object, index or -1 - index for a rejection, {called}, value).
        // The functions of one element share the {called} object.
        let combItemNative = try registerNativeFunction({ vm2, _, args in
            guard args.count >= 3 else { return .undefined }
            let mark = vm2.pushTempRoot(args[0])
            let gIdx = vm2.pushTempRoot(args[2])
            let vIdx = vm2.pushTempRoot(args.count > 3 ? args[3] : .undefined)
            defer { vm2.popTempRoots(to: mark) }
            let index = Int(args[1].asNumber ?? 0)
            if vm2.isTruthy(vm2.getProperty(vm2.tempRoot(at: gIdx), atomId: atomCalled)) { return .undefined }
            try vm2.setProperty(vm2.tempRoot(at: gIdx), atomId: atomCalled, value: .bool(true))
            try combinatorStep(vm2, boxIdx: mark, index: index < 0 ? -1 - index : index, state: index < 0 ? 2 : 1, valueIdx: vIdx)
            return .undefined
        }, name: "", length: 4)
        let combItemRoot = pinOldIntrinsicRoot(combItemNative)
        _ = allItemFnId

        let promiseCtor = try registerNativeFunction({ _, _, _ in
            throw VMError.jsException("TypeError: Promise constructor cannot be invoked without 'new'")
        }, name: "Promise", length: 1, isConstructor: true, constructor: { vm, _, args in
            guard let executor = args.first, vm.isCallable(executor) else {
                throw VMError.jsException("TypeError: Promise resolver is not a function")
            }
            let mark = vm.pushTempRoot(executor)
            defer { vm.popTempRoots(to: mark) }
            let promise = try allocPromiseObject(vm)
            let pIdx = vm.pushTempRoot(promise)
            let (resFn, rejFn) = try makeResolveRejectPair(vm, promise: vm.tempRoot(at: pIdx))
            let r1 = vm.pushTempRoot(resFn)
            let r2 = vm.pushTempRoot(rejFn)
            let (ok, errVal) = vm.callPreservingException(vm.tempRoot(at: mark), thisVal: .undefined, args: [vm.tempRoot(at: r1), vm.tempRoot(at: r2)])
            if !ok {
                _ = try vm.call(vm.tempRoot(at: r2), thisVal: .undefined, args: [errVal])
            }
            return vm.tempRoot(at: pIdx)
        }, prototype: promiseProto)
        if isMainRealm { setNativeFastKind(promiseCtor, CH_NATIVE_FAST_PROMISE_CTOR) }

        let promiseSpeciesGetter: NativeFunction = { _, thisVal, _ in thisVal }
        try defineAccessorValue(
            on: promiseCtor,
            name: "\(JSVM.symPrefix)species",
            getter: promiseSpeciesGetter,
            setter: nil,
            getterValue: try registerNativeFunction(promiseSpeciesGetter, name: "get [Symbol.species]", length: 0),
            attrs: [.configurable]
        )

        func newPromiseCapability(_ vm: JSVM, ctor: JSValue) throws -> (pIdx: Int, resIdx: Int, rejIdx: Int) {
            guard vm.isConstructorValue(ctor) else {
                throw VMError.jsException("TypeError: Promise constructor is not a constructor")
            }
            if vm.sameValue(ctor, vm.getOldIntrinsicRoot(promiseCtorRoot)) {
                let p = try allocPromiseObject(vm)
                let pIdx = vm.pushTempRoot(p)
                let (resFn, rejFn) = try makeResolveRejectPair(vm, promise: vm.tempRoot(at: pIdx))
                let resIdx = vm.pushTempRoot(resFn)
                let rejIdx = vm.pushTempRoot(rejFn)
                return (pIdx, resIdx, rejIdx)
            }
            let ctorIdx = vm.pushTempRoot(ctor)
            let boxPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let boxIdx = vm.pushTempRoot(.object(boxPtr))
            try vm.setProperty(vm.tempRoot(at: boxIdx), atomId: atomCapRes, value: .undefined)
            try vm.setProperty(vm.tempRoot(at: boxIdx), atomId: atomCapRej, value: .undefined)
            let execFn = try allocClosureWithUpvalues(vm, fnId: capExecFnId, upvalues: [vm.tempRoot(at: boxIdx), vm.getOldIntrinsicRoot(capExecRoot)])
            var execArg = execFn
            let p = try withUnsafePointer(to: &execArg) { ptr in
                try vm.constructValue(vm.tempRoot(at: ctorIdx), args: UnsafeBufferPointer(start: ptr, count: 1))
            }
            let pIdx = vm.pushTempRoot(p)
            let resFn = vm.getProperty(vm.tempRoot(at: boxIdx), atomId: atomCapRes)
            let rejFn = vm.getProperty(vm.tempRoot(at: boxIdx), atomId: atomCapRej)
            guard vm.isCallable(resFn) && vm.isCallable(rejFn) else {
                throw VMError.jsException("TypeError: Promise capability resolve or reject is not callable")
            }
            let resIdx = vm.pushTempRoot(resFn)
            let rejIdx = vm.pushTempRoot(rejFn)
            return (pIdx, resIdx, rejIdx)
        }

        func getPromiseResolve(_ vm: JSVM, ctor: JSValue) throws -> JSValue {
            let r = try vm.getPropertyThrowing(ctor, atomId: vm.internAtom("resolve"))
            guard vm.isCallable(r) else {
                throw VMError.jsException("TypeError: Promise resolve is not a function")
            }
            return r
        }

        let pProtoVal = JSValue.object(promiseProto)
        promiseCtorRoot = pinOldIntrinsicRoot(promiseCtor)
        try defineBuiltin(pProtoVal, name: "constructor", value: promiseCtor, attrs: .builtinMethod)
        try defineBuiltin(pProtoVal, name: JSVM.symToStringTag, value: try allocString("Promise", oldGen: true), attrs: .builtinMeta)
        /// Adds a reaction with the derived promise (or capability, or state of a combinator) at `childIdx` to the promise
        /// at `promiseIdx`. `element` is the index of the element of the combinator.
        func addReaction(_ vm: JSVM, promiseIdx: Int, onFIdx: Int, onRIdx: Int, childIdx: Int, element: Int? = nil) throws {
            let recPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
            let recIdx = vm.pushTempRoot(.object(recPtr))
            defer { vm.popTempRoots(to: recIdx) }
            vm.syncFromC()
            let svF = try vm.heap.packSmallValue(vm.tempRoot(at: onFIdx), roots: vm)
            let svR = try vm.heap.packSmallValue(vm.tempRoot(at: onRIdx), roots: vm)
            let svC = try vm.heap.packSmallValue(vm.tempRoot(at: childIdx), roots: vm)
            let curRecPtr = vm.tempRoot(at: recIdx).asPtr!
            let rawRec = vm.heap.rawPtr(curRecPtr)
            rawRec.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = recShapeId
            let slots = rawRec.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = svF.raw
            slots[1] = svR.raw
            slots[2] = svC.raw
            if let element { slots[3] = SmallValue.smi(Int32(element))!.raw }
            vm.heap.writeBarrier(container: curRecPtr.raw, stored: svF)
            vm.heap.writeBarrier(container: curRecPtr.raw, stored: svR)
            vm.heap.writeBarrier(container: curRecPtr.raw, stored: svC)
            vm.syncToC()

            let stVal = readInlineSlot(vm, vm.tempRoot(at: promiseIdx), expectedShape: promiseShapeId, slot: 0)
                ?? vm.getProperty(vm.tempRoot(at: promiseIdx), atomId: stateAtom)
            let st = Int(stVal.asNumber ?? 0)
            if st == 0 {
                try appendReaction(vm, promiseIdx: promiseIdx, recIdx: recIdx)
            } else {
                if st == 2 { try trackHandler(vm, promiseIdx: promiseIdx) }
                let result = readInlineSlot(vm, vm.tempRoot(at: promiseIdx), expectedShape: promiseShapeId, slot: 1)
                    ?? vm.getProperty(vm.tempRoot(at: promiseIdx), atomId: resultAtom)
                try queueReaction(vm, rec: vm.tempRoot(at: recIdx), state: st, result: result)
            }
        }

        func performOrdinaryPromiseThen(
            _ vm: JSVM,
            promiseIdx: Int,
            onFIdx: Int,
            onRIdx: Int
        ) throws -> JSValue {
            let childIdx = vm.pushTempRoot(try allocPromiseObject(vm))
            defer { vm.popTempRoots(to: childIdx) }
            try addReaction(vm, promiseIdx: promiseIdx, onFIdx: onFIdx, onRIdx: onRIdx, childIdx: childIdx)
            return vm.tempRoot(at: childIdx)
        }

        /// The job of `queueMicrotask(child, promise, CH_MICROTASK_FLAG_ADOPT)`: NewPromiseResolveThenableJob for a
        /// promise that had the built-in `then` when the pending promise `child` was resolved with it.
        func adoptPromise(_ vm: JSVM, child: JSValue, promise: JSValue) throws {
            let childIdx = vm.pushTempRoot(child)
            let pIdx = vm.pushTempRoot(promise)
            defer { vm.popTempRoots(to: childIdx) }
            if isPristinePromiseWithDefaultThen(vm, promise, defaultCtor: vm.getOldIntrinsicRoot(promiseCtorRoot)) {
                let undefIdx = vm.pushTempRoot(.undefined)
                try addReaction(vm, promiseIdx: pIdx, onFIdx: undefIdx, onRIdx: undefIdx, childIdx: childIdx)
                return
            }
            // Script code changed `then`, `constructor`, or @@species after that.
            try callThen(vm, then: vm.getOldIntrinsicRoot(defaultThenFnRoot!), thenableIdx: pIdx, promiseIdx: childIdx)
        }

        func allocFulfilledPrimitivePromise(_ vm: JSVM, value: JSValue) throws -> JSValue {
            let vIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: vIdx) }
            let p = try allocPromiseObject(vm)
            let pIdx = vm.pushTempRoot(p)
            vm.syncFromC()
            let sv = try vm.heap.packSmallValue(vm.tempRoot(at: vIdx), roots: vm)
            let pPtr = vm.tempRoot(at: pIdx).asPtr!
            let slots = vm.heap.rawPtr(pPtr).advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            slots[0] = SmallValue.smi(1)!.raw
            slots[1] = sv.raw
            slots[2] = CH_SV_UNDEFINED
            vm.heap.writeBarrier(container: pPtr.raw, stored: sv)
            vm.syncToC()
            return vm.tempRoot(at: pIdx)
        }

        func promiseSpeciesConstructor(_ vm: JSVM, _ promiseVal: JSValue) throws -> JSValue {
            let mark = vm.pushTempRoot(promiseVal)
            defer { vm.popTempRoots(to: mark) }
            let defaultCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            let ctorProp = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: vm.internAtom("constructor"))
            if ctorProp.isUndefined { return defaultCtor }
            guard ctorProp.isObject || ctorProp.isClosure else {
                throw VMError.jsException("TypeError: Promise constructor property is not an object")
            }
            let cIdx = vm.pushTempRoot(ctorProp)
            let species = try vm.getPropertyThrowing(vm.tempRoot(at: cIdx), atomId: vm.internAtom("\(JSVM.symPrefix)species"))
            if species.isUndefined || species.isNull { return defaultCtor }
            guard vm.isConstructorValue(species) else {
                throw VMError.jsException("TypeError: Promise species is not a constructor")
            }
            return species
        }

        func promiseResolveHelper(_ vm: JSVM, ctor: JSValue, value: JSValue) throws -> JSValue {
            let defaultCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            if vm.sameValue(ctor, defaultCtor) {
                if !value.isObject && !value.isClosure {
                    return try allocFulfilledPrimitivePromise(vm, value: value)
                }
                if isPristineIntrinsicPromise(vm, value, defaultCtor: defaultCtor) {
                    return value
                }
                let vIdx = vm.pushTempRoot(value)
                defer { vm.popTempRoots(to: vIdx) }
                if isNativePromise(vm, vm.tempRoot(at: vIdx)) {
                    let xCtor = try vm.getPropertyThrowing(vm.tempRoot(at: vIdx), atomId: vm.internAtom("constructor"))
                    if vm.sameValue(xCtor, defaultCtor) {
                        return vm.tempRoot(at: vIdx)
                    }
                }
                let p = try allocPromiseObject(vm)
                let pIdx = vm.pushTempRoot(p)
                try settlePromise(vm, promise: vm.tempRoot(at: pIdx), newState: 1, value: vm.tempRoot(at: vIdx))
                return vm.tempRoot(at: pIdx)
            }
            let mark = vm.pushTempRoot(ctor)
            let vIdx = vm.pushTempRoot(value)
            defer { vm.popTempRoots(to: mark) }
            if isNativePromise(vm, vm.tempRoot(at: vIdx)) {
                let xCtor = try vm.getPropertyThrowing(vm.tempRoot(at: vIdx), atomId: vm.internAtom("constructor"))
                if vm.sameValue(xCtor, vm.tempRoot(at: mark)) {
                    return vm.tempRoot(at: vIdx)
                }
            }
            let cap = try newPromiseCapability(vm, ctor: vm.tempRoot(at: mark))
            _ = try vm.call(vm.tempRoot(at: cap.resIdx), thisVal: .undefined, args: [vm.tempRoot(at: vIdx)])
            return vm.tempRoot(at: cap.pIdx)
        }

        let finallyExecNative = try registerNativeFunction({ vm, _, args in
            guard args.count >= 4 else { return .undefined }
            let ctorVal = args[0]
            let onFinally = args[1]
            let isReject = vm.isTruthy(args[2])
            let settledVal = args[3]
            let mark = vm.pushTempRoot(ctorVal)
            let fIdx = vm.pushTempRoot(onFinally)
            let vIdx = vm.pushTempRoot(settledVal)
            defer { vm.popTempRoots(to: mark) }
            let result = try vm.call(vm.tempRoot(at: fIdx), thisVal: .undefined, args: [])
            let resIdx = vm.pushTempRoot(result)
            let p = try promiseResolveHelper(vm, ctor: vm.tempRoot(at: mark), value: vm.tempRoot(at: resIdx))
            let pIdx = vm.pushTempRoot(p)
            let thunk = try allocClosureWithUpvalues(vm, fnId: isReject ? throwerFnId : valueThunkFnId, upvalues: [vm.tempRoot(at: vIdx)])
            let thIdx = vm.pushTempRoot(thunk)
            let defaultCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            if isPristinePromiseWithDefaultThen(vm, vm.tempRoot(at: pIdx), defaultCtor: defaultCtor) {
                let undefIdx = vm.pushTempRoot(.undefined)
                return try performOrdinaryPromiseThen(vm, promiseIdx: pIdx, onFIdx: thIdx, onRIdx: undefIdx)
            }
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: thenAtom)
            return try vm.call(thenFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: thIdx)])
        }, name: "", length: 4)
        let finallyExecRoot = pinOldIntrinsicRoot(finallyExecNative)

        let promiseThenFn = try registerNativeFunction({ vm, thisVal, args in
            guard isNativePromise(vm, thisVal) else {
                throw VMError.jsException("TypeError: Method Promise.prototype.then called on incompatible receiver")
            }
            let onFulfilled = args.count > 0 ? args[0] : .undefined
            let onRejected = args.count > 1 ? args[1] : .undefined
            let mark = vm.pushTempRoot(thisVal)
            let onFIdx = vm.pushTempRoot(onFulfilled)
            let onRIdx = vm.pushTempRoot(onRejected)
            defer { vm.popTempRoots(to: mark) }

            let defaultCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            if isPristinePromiseWithDefaultThen(vm, vm.tempRoot(at: mark), defaultCtor: defaultCtor) {
                return try performOrdinaryPromiseThen(vm, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx)
            }

            let speciesCtor = try promiseSpeciesConstructor(vm, vm.tempRoot(at: mark))
            let childIdx: Int
            let returnPromiseIdx: Int
            if vm.sameValue(speciesCtor, defaultCtor) {
                return try performOrdinaryPromiseThen(vm, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx)
            } else {
                let cap = try newPromiseCapability(vm, ctor: speciesCtor)
                let capBoxPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
                let capBoxIdx = vm.pushTempRoot(.object(capBoxPtr))
                try vm.defineOwnProperty(vm.tempRoot(at: capBoxIdx), atomId: atomCapRes, value: vm.tempRoot(at: cap.resIdx), attrs: .defaultData)
                try vm.defineOwnProperty(vm.tempRoot(at: capBoxIdx), atomId: atomCapRej, value: vm.tempRoot(at: cap.rejIdx), attrs: .defaultData)
                childIdx = capBoxIdx
                returnPromiseIdx = cap.pIdx
            }

            try addReaction(vm, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx, childIdx: childIdx)
            return vm.tempRoot(at: returnPromiseIdx)
        }, name: "then", length: 2)
        defaultThenFnRoot = pinOldIntrinsicRoot(promiseThenFn)
        if isMainRealm { setNativeFastKind(promiseThenFn, CH_NATIVE_FAST_PROMISE_THEN) }
        try defineBuiltin(pProtoVal, name: "then", value: promiseThenFn, attrs: .builtinMethod)

        try defineMethod(pProtoVal, "catch", length: 1) { vm, thisVal, args in
            let onRejected = args.isEmpty ? .undefined : args[0]
            let mark = vm.pushTempRoot(thisVal)
            let rIdx = vm.pushTempRoot(onRejected)
            defer { vm.popTempRoots(to: mark) }
            let defaultCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            if isPristinePromiseWithDefaultThen(vm, vm.tempRoot(at: mark), defaultCtor: defaultCtor) {
                let undefIdx = vm.pushTempRoot(.undefined)
                return try performOrdinaryPromiseThen(vm, promiseIdx: mark, onFIdx: undefIdx, onRIdx: rIdx)
            }
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: thenAtom)
            return try vm.call(thenFn, thisVal: vm.tempRoot(at: mark), args: [.undefined, vm.tempRoot(at: rIdx)])
        }
        if isMainRealm { setNativeFastKind(getProperty(pProtoVal, atomId: internAtom("catch")), CH_NATIVE_FAST_PROMISE_CATCH) }

        try defineMethod(pProtoVal, "finally", length: 1) { vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.prototype.finally called on non-object")
            }
            let onFinally = args.isEmpty ? .undefined : args[0]
            let mark = vm.pushTempRoot(thisVal)
            let fIdx = vm.pushTempRoot(onFinally)
            defer { vm.popTempRoots(to: mark) }
            let defaultCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            if isPristinePromiseWithDefaultThen(vm, vm.tempRoot(at: mark), defaultCtor: defaultCtor) {
                guard vm.isCallable(vm.tempRoot(at: fIdx)) else {
                    return try performOrdinaryPromiseThen(vm, promiseIdx: mark, onFIdx: fIdx, onRIdx: fIdx)
                }
                let execFn = vm.getOldIntrinsicRoot(finallyExecRoot)
                let onFul = try allocClosureWithUpvalues(vm, fnId: item4FnId, upvalues: [defaultCtor, vm.tempRoot(at: fIdx), .bool(false), execFn])
                let onFulIdx = vm.pushTempRoot(onFul)
                let onRej = try allocClosureWithUpvalues(vm, fnId: item4FnId, upvalues: [defaultCtor, vm.tempRoot(at: fIdx), .bool(true), execFn])
                let onRejIdx = vm.pushTempRoot(onRej)
                return try performOrdinaryPromiseThen(vm, promiseIdx: mark, onFIdx: onFulIdx, onRIdx: onRejIdx)
            }
            let speciesCtor = try promiseSpeciesConstructor(vm, vm.tempRoot(at: mark))
            let cIdx = vm.pushTempRoot(speciesCtor)
            guard vm.isCallable(vm.tempRoot(at: fIdx)) else {
                let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: thenAtom)
                return try vm.call(thenFn, thisVal: vm.tempRoot(at: mark), args: [vm.tempRoot(at: fIdx), vm.tempRoot(at: fIdx)])
            }
            let execFn = vm.getOldIntrinsicRoot(finallyExecRoot)
            let onFul = try allocClosureWithUpvalues(vm, fnId: item4FnId, upvalues: [vm.tempRoot(at: cIdx), vm.tempRoot(at: fIdx), .bool(false), execFn])
            let onFulIdx = vm.pushTempRoot(onFul)
            let onRej = try allocClosureWithUpvalues(vm, fnId: item4FnId, upvalues: [vm.tempRoot(at: cIdx), vm.tempRoot(at: fIdx), .bool(true), execFn])
            let onRejIdx = vm.pushTempRoot(onRej)
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: mark), atomId: thenAtom)
            return try vm.call(thenFn, thisVal: vm.tempRoot(at: mark), args: [vm.tempRoot(at: onFulIdx), vm.tempRoot(at: onRejIdx)])
        }

        try defineMethod(promiseCtor, "resolve", length: 1) { vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.resolve called on non-object")
            }
            let val = args.isEmpty ? .undefined : args[0]
            return try promiseResolveHelper(vm, ctor: thisVal, value: val)
        }
        setNativeFastKind(getProperty(promiseCtor, atomId: internAtom("resolve")), CH_NATIVE_FAST_PROMISE_RESOLVE)

        try defineMethod(promiseCtor, "reject", length: 1) { vm, thisVal, args in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.reject called on non-object")
            }
            let val = args.isEmpty ? .undefined : args[0]
            let mark = vm.pushTempRoot(thisVal)
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            let cap = try newPromiseCapability(vm, ctor: vm.tempRoot(at: mark))
            _ = try vm.call(vm.tempRoot(at: cap.rejIdx), thisVal: .undefined, args: [vm.tempRoot(at: vIdx)])
            return vm.tempRoot(at: cap.pIdx)
        }

        // Intrinsic Promise helpers for async/await lowering (immune to monkey-patched Promise or Promise.prototype.then)
        try setGlobal("__ch_promise_new", try registerNativeFunction({ vm, _, args in
            guard let exec = args.first, vm.isCallable(exec) else {
                throw VMError.jsException("TypeError: Promise resolver is not a function")
            }
            let mark = vm.pushTempRoot(exec)
            defer { vm.popTempRoots(to: mark) }
            let promise = try allocPromiseObject(vm)
            let pIdx = vm.pushTempRoot(promise)
            let (resFn, rejFn) = try makeResolveRejectPair(vm, promise: vm.tempRoot(at: pIdx))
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
            try allocPromiseObject(vm)
        }, name: "", length: 0)
        setNativeFastKind(asyncPromiseFn, CH_NATIVE_FAST_ASYNC_PROMISE)
        try setGlobal("__ch_async_promise", asyncPromiseFn)

        let asyncResolveFn = try registerNativeFunction({ vm, _, args in
            guard let p = args.first else { return .undefined }
            let val = args.count > 1 ? args[1] : .undefined
            try settlePromise(vm, promise: p, newState: 1, value: val)
            return .undefined
        }, name: "", length: 2)
        setNativeFastKind(asyncResolveFn, CH_NATIVE_FAST_ASYNC_RESOLVE)
        try setGlobal("__ch_async_resolve", asyncResolveFn)
        if activeRealmId == 0 {
            self.settlePromiseHook = { vm, p, st, v in
                try settlePromise(vm, promise: p, newState: st, value: v)
            }
            self.allocPromiseHook = { vm in
                try allocPromiseObject(vm)
            }
            self.runReactionHook = { vm, rec, st, v in
                try runReaction(vm, rec: rec, state: st, value: v)
            }
            self.adoptPromiseHook = { vm, child, p in
                try adoptPromise(vm, child: child, promise: p)
            }
            self.awaitDirectHook = { vm, awaited, resumeCl in
                if !awaited.isObject && !awaited.isClosure {
                    vm.queueMicrotask(resumeCl, arg0: awaited, swallowJSException: true)
                    return
                }
                let pCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
                if isPristineIntrinsicPromise(vm, awaited, defaultCtor: pCtor),
                   let stVal = readInlineSlot(vm, awaited, expectedShape: promiseShapeId, slot: 0) {
                    let st = Int(stVal.asNumber ?? 0)
                    if st == 1 || (st == 2 && unhandledMark(vm, awaited) == nil) {
                        let resVal = readInlineSlot(vm, awaited, expectedShape: promiseShapeId, slot: 1) ?? .undefined
                        vm.queueMicrotaskWithFlags(
                            resumeCl,
                            arg0: resVal,
                            swallowJSException: true,
                            flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                        )
                        return
                    }
                }
                let mark = vm.pushTempRoot(awaited)
                let clIdx = vm.pushTempRoot(resumeCl)
                defer { vm.popTempRoots(to: mark) }
                let p: JSValue
                do {
                    p = try promiseResolveHelper(vm, ctor: pCtor, value: vm.tempRoot(at: mark))
                } catch VMError.jsException(let msg) {
                    let err: JSValue
                    if vm.hasPendingJSException {
                        vm.hasPendingJSException = false
                        err = JSValue(raw: vm.statePtr.pointee.exception)
                    } else {
                        err = try vm.makeErrorFromExceptionMessage(msg)
                    }
                    vm.queueMicrotaskWithFlags(
                        vm.tempRoot(at: clIdx),
                        arg0: err,
                        swallowJSException: true,
                        flags: CH_MICROTASK_FLAG_ARG1_TRUE
                    )
                    return
                }
                let pIdx = vm.pushTempRoot(p)
                let stVal = readInlineSlot(vm, vm.tempRoot(at: pIdx), expectedShape: promiseShapeId, slot: 0)
                    ?? vm.getProperty(vm.tempRoot(at: pIdx), atomId: stateAtom)
                let st = Int(stVal.asNumber ?? 0)
                if st == 0 {
                    try appendReaction(vm, promiseIdx: pIdx, recIdx: clIdx)
                } else {
                    if st == 2 { try trackHandler(vm, promiseIdx: pIdx) }
                    let resVal = readInlineSlot(vm, vm.tempRoot(at: pIdx), expectedShape: promiseShapeId, slot: 1)
                        ?? vm.getProperty(vm.tempRoot(at: pIdx), atomId: resultAtom)
                    vm.queueMicrotaskWithFlags(
                        vm.tempRoot(at: clIdx),
                        arg0: resVal,
                        swallowJSException: true,
                        flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                    )
                }
            }
        }

        let asyncRejectFn = try registerNativeFunction({ vm, _, args in
            guard let p = args.first else { return .undefined }
            let val = args.count > 1 ? args[1] : .undefined
            try settlePromise(vm, promise: p, newState: 2, value: val)
            return .undefined
        }, name: "", length: 2)
        setNativeFastKind(asyncRejectFn, CH_NATIVE_FAST_ASYNC_REJECT)
        try setGlobal("__ch_async_reject", asyncRejectFn)

        // `return val` in an async function without `await`: always a new promise, also when `val` is a promise.
        let asyncPromiseResolveFn = try registerNativeFunction({ vm, _, args in
            let val = args.isEmpty ? .undefined : args[0]
            if !val.isObject && !val.isClosure {
                return try allocFulfilledPrimitivePromise(vm, value: val)
            }
            let vIdx = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: vIdx) }
            let pIdx = vm.pushTempRoot(try allocPromiseObject(vm))
            try settlePromise(vm, promise: vm.tempRoot(at: pIdx), newState: 1, value: vm.tempRoot(at: vIdx))
            return vm.tempRoot(at: pIdx)
        }, name: "", length: 1)
        setNativeFastKind(asyncPromiseResolveFn, CH_NATIVE_FAST_ASYNC_PROMISE_RESOLVE)
        try setGlobal("__ch_promise_resolve", asyncPromiseResolveFn)

        try setGlobal("__ch_promise_reject", try registerNativeFunction({ vm, _, args in
            let val = args.isEmpty ? .undefined : args[0]
            let mark = vm.pushTempRoot(val)
            defer { vm.popTempRoots(to: mark) }
            let p = try allocPromiseObject(vm)
            let pIdx = vm.pushTempRoot(p)
            try settlePromise(vm, promise: vm.tempRoot(at: pIdx), newState: 2, value: vm.tempRoot(at: mark))
            return vm.tempRoot(at: pIdx)
        }, name: "", length: 1))

        let awaitThenFn = try registerNativeFunction({ vm, _, args in
            let awaited = args.isEmpty ? .undefined : args[0]
            let onFulfilled = args.count > 1 ? args[1] : .undefined
            let isDirectStep = args.count == 2 && onFulfilled.isClosure
            let onRejected = args.count > 2 ? args[2] : .undefined
            // Fast path 1: primitive awaited value needs no intermediate Promise or reaction record.
            if !awaited.isObject && !awaited.isClosure {
                if vm.isCallable(onFulfilled) {
                    vm.queueMicrotask(onFulfilled, arg0: awaited, swallowJSException: true)
                }
                return .undefined
            }
            let pCtor = vm.getOldIntrinsicRoot(promiseCtorRoot)
            // Fast path 2: already-settled pristine intrinsic Promise queues the continuation directly.
            if isPristineIntrinsicPromise(vm, awaited, defaultCtor: pCtor),
               let stVal = readInlineSlot(vm, awaited, expectedShape: promiseShapeId, slot: 0) {
                let st = Int(stVal.asNumber ?? 0)
                if st == 1 || (st == 2 && unhandledMark(vm, awaited) == nil) {
                    let resVal = readInlineSlot(vm, awaited, expectedShape: promiseShapeId, slot: 1) ?? .undefined
                    if isDirectStep {
                        vm.queueMicrotaskWithFlags(
                            onFulfilled,
                            arg0: resVal,
                            swallowJSException: true,
                            flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                        )
                    } else {
                        let handler = (st == 1) ? onFulfilled : onRejected
                        if vm.isCallable(handler) {
                            vm.queueMicrotask(handler, arg0: resVal, swallowJSException: true)
                        }
                    }
                    return .undefined
                }
            }
            let mark = vm.pushTempRoot(awaited)
            let onFIdx = vm.pushTempRoot(onFulfilled)
            let onRIdx = vm.pushTempRoot(onRejected)
            defer { vm.popTempRoots(to: mark) }
            let p = try promiseResolveHelper(vm, ctor: pCtor, value: vm.tempRoot(at: mark))
            let pIdx = vm.pushTempRoot(p)
            let stVal = readInlineSlot(vm, vm.tempRoot(at: pIdx), expectedShape: promiseShapeId, slot: 0)
                ?? vm.getProperty(vm.tempRoot(at: pIdx), atomId: stateAtom)
            let st = Int(stVal.asNumber ?? 0)
            if st == 0 {
                if isDirectStep {
                    try appendReaction(vm, promiseIdx: pIdx, recIdx: onFIdx)
                } else {
                    let recPtr = try vm.allocObjectCell(inlineCap: 4, proto: .null)
                    let recIdx = vm.pushTempRoot(.object(recPtr))
                    vm.syncFromC()
                    let svF = try vm.heap.packSmallValue(vm.tempRoot(at: onFIdx), roots: vm)
                    let svR = try vm.heap.packSmallValue(vm.tempRoot(at: onRIdx), roots: vm)
                    let curRecPtr = vm.tempRoot(at: recIdx).asPtr!
                    let rawRec = vm.heap.rawPtr(curRecPtr)
                    rawRec.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = recShapeId
                    let slots = rawRec.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                    slots[0] = svF.raw
                    slots[1] = svR.raw
                    slots[2] = CH_SV_UNDEFINED
                    vm.heap.writeBarrier(container: curRecPtr.raw, stored: svF)
                    vm.heap.writeBarrier(container: curRecPtr.raw, stored: svR)
                    vm.syncToC()

                    try appendReaction(vm, promiseIdx: pIdx, recIdx: recIdx)
                }
            } else {
                if st == 2 { try trackHandler(vm, promiseIdx: pIdx) }
                let resVal = readInlineSlot(vm, vm.tempRoot(at: pIdx), expectedShape: promiseShapeId, slot: 1)
                    ?? vm.getProperty(vm.tempRoot(at: pIdx), atomId: resultAtom)
                if isDirectStep {
                    vm.queueMicrotaskWithFlags(
                        vm.tempRoot(at: onFIdx),
                        arg0: resVal,
                        swallowJSException: true,
                        flags: st == 2 ? CH_MICROTASK_FLAG_ARG1_TRUE : 0
                    )
                } else {
                    let handler = st == 1 ? vm.tempRoot(at: onFIdx) : vm.tempRoot(at: onRIdx)
                    if vm.isCallable(handler) {
                        vm.queueMicrotask(handler, arg0: resVal, swallowJSException: true)
                    }
                }
            }
            return .undefined
        }, name: "", length: 3)
        setNativeFastKind(awaitThenFn, CH_NATIVE_FAST_AWAIT_THEN)
        try setGlobal("__ch_await_then", awaitThenFn)

        // Direct PerformPromiseThen without SpeciesConstructor lookup (ES 27.1.4.4 AsyncFromSyncIteratorContinuation)
        try setGlobal("__ch_perform_promise_then", try registerNativeFunction({ vm, _, args in
            let p = args.isEmpty ? .undefined : args[0]
            let onFulfilled = args.count > 1 ? args[1] : .undefined
            let onRejected = args.count > 2 ? args[2] : .undefined
            let mark = vm.pushTempRoot(p)
            let onFIdx = vm.pushTempRoot(onFulfilled)
            let onRIdx = vm.pushTempRoot(onRejected)
            defer { vm.popTempRoots(to: mark) }
            return try performOrdinaryPromiseThen(vm, promiseIdx: mark, onFIdx: onFIdx, onRIdx: onRIdx)
        }, name: "", length: 3))

        try defineMethod(promiseCtor, "withResolvers", length: 0) { vm, thisVal, _ in
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise.withResolvers called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            defer { vm.popTempRoots(to: mark) }
            let cap = try newPromiseCapability(vm, ctor: vm.tempRoot(at: mark))
            let outPtr = try vm.allocObjectCell(inlineCap: 4, proto: vm.objectProto)
            let outIdx = vm.pushTempRoot(.object(outPtr))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("promise"), value: vm.tempRoot(at: cap.pIdx))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("resolve"), value: vm.tempRoot(at: cap.resIdx))
            try vm.setProperty(vm.tempRoot(at: outIdx), atomId: vm.internAtom("reject"), value: vm.tempRoot(at: cap.rejIdx))
            return vm.tempRoot(at: outIdx)
        }

        let iterSymAtom = internAtom(JSVM.symIterator)

        /// A combinator call: the indexes of the temp roots.
        struct Combinator {
            var kind: UInt32
            var ctorIdx: Int
            var promiseIdx: Int
            var boxIdx: Int
            /// The functions for `then`. For the intrinsic constructor, `undefined` until something needs them.
            var resolveIdx: Int
            var rejectIdx: Int
            var isIntrinsic: Bool
            /// Promise.resolve of the constructor.
            var promiseResolveIdx = -1
            var callsPromiseResolve = true
        }

        /// The steps before the first element that cannot reject the new promise.
        func beginCombinator(_ vm: JSVM, ctorIdx: Int, kind: UInt32) throws -> Combinator {
            let isIntrinsic = vm.sameValue(vm.tempRoot(at: ctorIdx), vm.getOldIntrinsicRoot(promiseCtorRoot))
            let promiseIdx, resolveIdx, rejectIdx: Int
            if isIntrinsic {
                promiseIdx = vm.pushTempRoot(try allocPromiseObject(vm))
                resolveIdx = vm.pushTempRoot(.undefined)
                rejectIdx = vm.pushTempRoot(.undefined)
            } else {
                (promiseIdx, resolveIdx, rejectIdx) = try newPromiseCapability(vm, ctor: vm.tempRoot(at: ctorIdx))
            }
            let boxIdx = try allocPromiseBox(vm, promiseIdx: promiseIdx, inlineCap: UInt16(CH_COMB_KEYS) + 1)
            try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_REMAINING, .number(1))
            try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_KIND, .number(Double(kind)))
            if !isIntrinsic {
                try setCombSlot(vm, boxIdx: boxIdx, CH_COMB_FINISH, vm.tempRoot(at: kind == CH_COMB_KIND_ANY ? rejectIdx : resolveIdx))
            }
            return Combinator(kind: kind, ctorIdx: ctorIdx, promiseIdx: promiseIdx, boxIdx: boxIdx, resolveIdx: resolveIdx,
                rejectIdx: rejectIdx, isIntrinsic: isIntrinsic)
        }

        /// Reads `resolve` of the constructor, and makes the arrays for the results. It pushes temp roots.
        func openCombinator(_ vm: JSVM, _ comb: inout Combinator) throws {
            let promiseResolve = try getPromiseResolve(vm, ctor: vm.tempRoot(at: comb.ctorIdx))
            comb.promiseResolveIdx = vm.pushTempRoot(promiseResolve)
            comb.callsPromiseResolve = !(isMainRealm && comb.isIntrinsic && vm.nativeFastKind(of: promiseResolve) == CH_NATIVE_FAST_PROMISE_RESOLVE)
        }

        /// The steps for one element: `then` of `Promise.resolve(item)` gets the functions for the element. When `then` is
        /// the built-in function of an intrinsic promise, no script code can see these functions, and a
        /// reaction record replaces them.
        func addCombinatorElement(_ vm: JSVM, _ comb: Combinator, index: Int, item: JSValue) throws {
            let mark = vm.pushTempRoot(item)
            defer { vm.popTempRoots(to: mark) }
            // The array is gone when the host ran jobs inside the iterator, and one of them settled the result.
            if case let values = combSlot(vm, boxIdx: comb.boxIdx, CH_COMB_VALUES), values.isObject {
                try vm.arrayPush(arrayVal: values, element: .undefined)
            }
            let promise = comb.callsPromiseResolve
                ? try vm.call(vm.tempRoot(at: comb.promiseResolveIdx), thisVal: vm.tempRoot(at: comb.ctorIdx), args: [vm.tempRoot(at: mark)])
                : try promiseResolveHelper(vm, ctor: vm.tempRoot(at: comb.ctorIdx), value: vm.tempRoot(at: mark))
            let pIdx = vm.pushTempRoot(promise)
            if comb.kind != CH_COMB_KIND_RACE {
                let remaining = (combSlot(vm, boxIdx: comb.boxIdx, CH_COMB_REMAINING).asNumber ?? 1) + 1
                try setCombSlot(vm, boxIdx: comb.boxIdx, CH_COMB_REMAINING, .number(remaining))
            }
            if comb.isIntrinsic, isPristinePromiseWithDefaultThen(vm, promise, defaultCtor: vm.getOldIntrinsicRoot(promiseCtorRoot)) {
                let undefIdx = vm.pushTempRoot(.undefined)
                try addReaction(vm, promiseIdx: pIdx, onFIdx: undefIdx, onRIdx: undefIdx, childIdx: comb.boxIdx, element: index)
                return
            }
            if vm.tempRoot(at: comb.resolveIdx).isUndefined {
                let (resolve, reject) = try makeResolveRejectPair(vm, boxIdx: comb.boxIdx)
                vm.tempRoots[comb.resolveIdx] = resolve
                vm.tempRoots[comb.rejectIdx] = reject
            }
            var onFulfilledIdx = comb.resolveIdx, onRejectedIdx = comb.rejectIdx
            if comb.kind != CH_COMB_KIND_RACE {
                let calledIdx = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: 2, proto: .null)))
                try vm.setProperty(vm.tempRoot(at: calledIdx), atomId: atomCalled, value: .bool(false))
                func elementFunction(_ number: Int) throws -> Int {
                    vm.pushTempRoot(try allocClosureWithUpvalues(vm, fnId: item4FnId, upvalues: [
                        vm.tempRoot(at: comb.boxIdx), .number(Double(number)), vm.tempRoot(at: calledIdx), vm.getOldIntrinsicRoot(combItemRoot),
                    ]))
                }
                if comb.kind != CH_COMB_KIND_ANY { onFulfilledIdx = try elementFunction(index) }
                if comb.kind != CH_COMB_KIND_ALL, comb.kind != CH_COMB_KIND_ALL_KEYED { onRejectedIdx = try elementFunction(-1 - index) }
            }
            let thenFn = try vm.getPropertyThrowing(vm.tempRoot(at: pIdx), atomId: thenAtom)
            _ = try vm.call(thenFn, thisVal: vm.tempRoot(at: pIdx), args: [vm.tempRoot(at: onFulfilledIdx), vm.tempRoot(at: onRejectedIdx)])
        }

        /// Rejects the promise of the combinator after an error in one of its steps.
        func failCombinator(_ vm: JSVM, _ comb: Combinator, errorIdx: Int) throws {
            if comb.isIntrinsic {
                try settleBox(vm, boxIdx: comb.boxIdx, state: 2, valueIdx: errorIdx)
            } else {
                _ = try vm.call(vm.tempRoot(at: comb.rejectIdx), thisVal: .undefined, args: [vm.tempRoot(at: errorIdx)])
            }
        }

        // Promise.all, allSettled, any, and race for all iterables (ch_interp_promise_combinator does the usual cases in C)
        func runPromiseCombinator(_ vm: JSVM, thisVal: JSValue, iterableArg: JSValue, kind: UInt32) throws -> JSValue {
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise combinator called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let argIdx = vm.pushTempRoot(iterableArg)
            defer { vm.popTempRoots(to: mark) }
            var comb = try beginCombinator(vm, ctorIdx: mark, kind: kind)

            var iterIdx = -1
            var iterDone = true
            do {
                try openCombinator(vm, &comb)
                let src = vm.tempRoot(at: argIdx)
                if src.isNull || src.isUndefined {
                    throw VMError.jsException("TypeError: Cannot convert undefined or null to object")
                }
                let iterMethod = try vm.getPropertyThrowing(src, atomId: iterSymAtom)
                guard vm.isCallable(iterMethod) else {
                    throw VMError.jsException("TypeError: Argument is not iterable")
                }
                let nextIdx: Int
                (iterIdx, nextIdx) = try vm.openIterator(itemsIdx: argIdx, methodIdx: vm.pushTempRoot(iterMethod))
                if kind != CH_COMB_KIND_RACE {
                    try setCombSlot(vm, boxIdx: comb.boxIdx, CH_COMB_VALUES, vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
                }
                var index = 0
                while let item = try vm.iteratorStepValue(iterIdx: iterIdx, nextIdx: nextIdx) {
                    iterDone = false
                    try addCombinatorElement(vm, comb, index: index, item: item)
                    iterDone = true
                    index += 1
                }
                if kind != CH_COMB_KIND_RACE { try countCombinatorElement(vm, boxIdx: comb.boxIdx, kind: kind) }
            } catch {
                let errorIdx = vm.pushTempRoot(captureThrownJSValue(vm, error))
                if !iterDone { vm.iteratorCloseAbrupt(vm.tempRoot(at: iterIdx)) }
                try failCombinator(vm, comb, errorIdx: errorIdx)
            }
            return vm.tempRoot(at: comb.promiseIdx)
        }

        for (name, kind, fastKind) in [
            ("all", CH_COMB_KIND_ALL, CH_NATIVE_FAST_PROMISE_ALL),
            ("allSettled", CH_COMB_KIND_ALL_SETTLED, CH_NATIVE_FAST_PROMISE_ALL_SETTLED),
            ("any", CH_COMB_KIND_ANY, CH_NATIVE_FAST_PROMISE_ANY),
            ("race", CH_COMB_KIND_RACE, CH_NATIVE_FAST_PROMISE_RACE),
        ] {
            let function = try registerNativeFunction({ vm, thisVal, args in
                try runPromiseCombinator(vm, thisVal: thisVal, iterableArg: args.first ?? .undefined, kind: kind)
            }, name: name, length: 1)
            try defineBuiltin(promiseCtor, name: name, value: function, attrs: .builtinMethod)
            if isMainRealm { setNativeFastKind(function, fastKind) }
        }

        func runPromiseKeyedCombinator(_ vm: JSVM, thisVal: JSValue, promisesArg: JSValue, settled: Bool) throws -> JSValue {
            guard thisVal.isObject || thisVal.isClosure else {
                throw VMError.jsException("TypeError: Promise combinator called on non-object")
            }
            let mark = vm.pushTempRoot(thisVal)
            let argIdx = vm.pushTempRoot(promisesArg)
            defer { vm.popTempRoots(to: mark) }
            let kind = settled ? CH_COMB_KIND_ALL_SETTLED_KEYED : CH_COMB_KIND_ALL_KEYED
            var comb = try beginCombinator(vm, ctorIdx: mark, kind: kind)

            do {
                try openCombinator(vm, &comb)

                let src = vm.tempRoot(at: argIdx)
                guard src.isObject || src.isClosure else {
                    throw VMError.jsException("TypeError: Argument to keyed Promise combinator must be an object")
                }

                // [[OwnPropertyKeys]]() (handles Proxy ownKeys trap + string + symbol keys)
                let allKeys: JSValue
                if vm.isProxyValue(src) {
                    allKeys = try vm.proxyOwnKeys(proxy: src)
                } else {
                    let names = try vm.ownPropertyNamesArray(src, onlyEnumerable: false)
                    let nIdx = vm.pushTempRoot(names)
                    let syms = try vm.ownPropertySymbolsArray(vm.tempRoot(at: argIdx))
                    let sIdx = vm.pushTempRoot(syms)
                    let slen = vm.getArrayLikeLength(syms)
                    for i in 0..<slen {
                        let s = vm.getIndexedElement(vm.tempRoot(at: sIdx), index: i)
                        try vm.arrayPush(arrayVal: vm.tempRoot(at: nIdx), element: s)
                    }
                    allKeys = vm.tempRoot(at: nIdx)
                    vm.popTempRoots(to: nIdx)
                }
                let allKeysIdx = vm.pushTempRoot(allKeys)
                let keyCount = vm.getArrayLikeLength(allKeys)

                try setCombSlot(vm, boxIdx: comb.boxIdx, CH_COMB_KEYS, vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
                try setCombSlot(vm, boxIdx: comb.boxIdx, CH_COMB_VALUES, vm.allocArray(capacity: 4, elementsKind: UInt16(CH_ELEM_PACKED_SV)))
                var index = 0
                for ki in 0..<keyCount {
                    let kVal = vm.getIndexedElement(vm.tempRoot(at: allKeysIdx), index: ki)
                    let kValIdx = vm.pushTempRoot(kVal)
                    let keyStr = try vm.toPropertyKey(vm.tempRoot(at: kValIdx))
                    guard let desc = try vm.getOwnPropertyDescriptorInfo(vm.tempRoot(at: argIdx), key: keyStr) else {
                        vm.popTempRoots(to: kValIdx)
                        continue
                    }
                    let isEnum: Bool
                    switch desc {
                    case .data(_, let attrs), .accessor(_, _, let attrs):
                        isEnum = attrs.contains(.enumerable)
                    }
                    if !isEnum {
                        vm.popTempRoots(to: kValIdx)
                        continue
                    }
                    let propVal = try vm.getPropertyThrowing(vm.tempRoot(at: argIdx), atomId: vm.internAtom(keyStr))
                    let propIdx = vm.pushTempRoot(propVal)
                    if case let keys = combSlot(vm, boxIdx: comb.boxIdx, CH_COMB_KEYS), keys.isObject {
                        try vm.arrayPush(arrayVal: keys, element: vm.tempRoot(at: kValIdx))
                    }
                    try addCombinatorElement(vm, comb, index: index, item: vm.tempRoot(at: propIdx))
                    vm.popTempRoots(to: kValIdx)
                    index += 1
                }
                try countCombinatorElement(vm, boxIdx: comb.boxIdx, kind: kind)
            } catch {
                try failCombinator(vm, comb, errorIdx: vm.pushTempRoot(captureThrownJSValue(vm, error)))
            }
            return vm.tempRoot(at: comb.promiseIdx)
        }

        try defineMethod(promiseCtor, "allKeyed", length: 1) { vm, thisVal, args in
            try runPromiseKeyedCombinator(vm, thisVal: thisVal, promisesArg: args.first ?? .undefined, settled: false)
        }

        try defineMethod(promiseCtor, "allSettledKeyed", length: 1) { vm, thisVal, args in
            try runPromiseKeyedCombinator(vm, thisVal: thisVal, promisesArg: args.first ?? .undefined, settled: true)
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
                return try promiseResolveHelper(vm, ctor: vm.tempRoot(at: mark), value: vm.tempRoot(at: outIdx))
            } else {
                let cap = try newPromiseCapability(vm, ctor: vm.tempRoot(at: mark))
                _ = try vm.call(vm.tempRoot(at: cap.rejIdx), thisVal: .undefined, args: [vm.tempRoot(at: outIdx)])
                return vm.tempRoot(at: cap.pIdx)
            }
        }

        try defineBuiltin(.object(globalObject), name: "Promise", value: promiseCtor, attrs: .builtinMethod)
        let finalProtoShape = heap.rawPtr(promiseProto).load(as: ChCellHeader.self).extra
        let finalCtorSlot = shapes.lookupSlot(shapeId: finalProtoShape, atomId: internAtom("constructor")) ?? .max
        let finalThenSlot = shapes.lookupSlot(shapeId: finalProtoShape, atomId: thenAtom) ?? .max
        realmPristinePromiseProtoShape = finalProtoShape
        realmPromiseProtoCtorSlot = finalCtorSlot
        realmPromiseProtoThenSlot = finalThenSlot
        if let ctorPtr = promiseCtor.asPtr, !ctorPtr.isNull {
            let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
            if nf.hostId != 0 {
                let propsPtr = HeapPtr32(unchecked: nf.hostId)
                let cPropsShape = heap.rawPtr(propsPtr).load(as: ChCellHeader.self).extra
                realmPristinePromiseCtorShape = cPropsShape
                let spSlot = shapes.lookupSlot(shapeId: cPropsShape, atomId: internAtom("\(JSVM.symPrefix)species")) ?? .max
                realmPromiseCtorSpeciesSlot = spSlot
                if spSlot != .max, let spSv = readObjSlotRaw(self, objPtr: propsPtr, slot: spSlot),
                   (spSv & CH_STAG_MASK) == CH_STAG_OBJECT {
                    let accOff = spSv & ~UInt32(7)
                    if accOff != 0 {
                        let acc = heap.rawPtr(HeapPtr32(unchecked: accOff)).load(as: ChAccessorCell.self)
                        if UInt32(acc.header.kind) == CH_CELL_ACCESSOR &&
                            (acc.header.aux & UInt16(CH_ACC_AUX_JS_GETTER)) == 0 {
                            realmPromiseCtorSpeciesGetterId = acc.getterFnId
                        }
                    }
                }
            }
        }
        if activeRealmId == 0 {
            self.defaultPromiseCtor = promiseCtor
            self.promiseShapeId = promiseShapeId
            self.promiseRecShapeId = recShapeId
            self.promiseBoxShapeId = boxShapeId
            self.promiseSettleFn = settleBoxNative
            self.pristinePromiseProtoThenSlot = finalThenSlot
            self.pristinePromiseCtorSpeciesSlot = realmPromiseCtorSpeciesSlot
            self.pristinePromiseCtorSpeciesGetterId = realmPromiseCtorSpeciesGetterId
            self.pristinePromiseProtoShape = finalProtoShape
            self.pristinePromiseProtoCtorSlot = finalCtorSlot
            if let ctorPtr = promiseCtor.asPtr, !ctorPtr.isNull {
                let nf = heap.rawPtr(ctorPtr).load(as: ChNativeFnCell.self)
                if nf.hostId != 0 {
                    let cPropsShape = heap.rawPtr(HeapPtr32(unchecked: nf.hostId)).load(as: ChCellHeader.self).extra
                    self.pristinePromiseCtorShape = cPropsShape
                    self.pristinePromiseCtorResolveSlot = shapes.lookupSlot(shapeId: cPropsShape, atomId: internAtom("resolve")) ?? .max
                }
            }
            syncToC()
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
        withBoundary {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
            return UInt32(heap.rawPtr(ptr).load(as: ChCellHeader.self).kind) == CH_CELL_JSI_HOST_OBJ
        }
    }

    public func getJsiHostObjectContext(_ val: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_JSI_HOST_OBJ else { return nil }
            let idx = Int(hdr.extra)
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
        withBoundary {
            guard let container = try? resolveNativeStateContainer(objVal, createIfNeeded: false) else {
                return false
            }
            let hdr = heap.rawPtr(container).load(as: ChCellHeader.self)
            return (hdr.flags & UInt8(CH_FLAG_NATIVE_STATE)) != 0
        }
    }

    public func getNativeStateContext(_ objVal: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            guard let container = try? resolveNativeStateContainer(objVal, createIfNeeded: false) else {
                return nil
            }
            let raw = heap.rawPtr(container)
            let hdr = raw.load(as: ChCellHeader.self)
            guard (hdr.flags & UInt8(CH_FLAG_NATIVE_STATE)) != 0 else { return nil }
            let atom = internAtom(JSVM.nativeStateAtomName)
            guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) else { return nil }
            let slotVal: JSValue
            if slot < hdr.aux {
                let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                slotVal = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
            } else {
                let oc = raw.load(as: ChObjectCell.self)
                guard oc.overflow != 0 else { return nil }
                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                slotVal = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
            }
            guard slotVal.isObject, let nsPtr = slotVal.asPtr, !nsPtr.isNull else { return nil }
            let nsHdr = heap.rawPtr(nsPtr).load(as: ChCellHeader.self)
            guard UInt32(nsHdr.kind) == CH_CELL_NATIVE_STATE else { return nil }
            let idx = Int(nsHdr.extra)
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
        withBoundary {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return false }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            return UInt32(hdr.kind) == CH_CELL_NATIVE_FN
                && (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0
                && hdr.aux == UInt16(CH_JSI_FN_AUX_HOST_FN)
        }
    }

    public func getJsiHostFunctionContext(_ val: JSValue) -> UnsafeMutableRawPointer? {
        withBoundary {
            guard val.isObject, let ptr = val.asPtr, !ptr.isNull else { return nil }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_NATIVE_FN
                && (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0
                && hdr.aux == UInt16(CH_JSI_FN_AUX_HOST_FN) else {
                return nil
            }
            let idx = Int(hdr.extra)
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

    // MARK: - WeakObject (Flat Generational Table, Zero Strong Rooting)

    public func allocWeakObject(_ objVal: JSValue) -> WeakObjectHandle {
        withBoundary {
            let targetPtr: HeapPtr32
            let tag: UInt64
            if objVal.isObject, let p = objVal.asPtr, !p.isNull {
                targetPtr = p
                tag = CH_PTAG_OBJECT
            } else if objVal.isClosure, let p = objVal.asPtr, !p.isNull {
                targetPtr = p
                tag = CH_PTAG_CLOSURE
            } else {
                targetPtr = .null
                tag = CH_PTAG_OBJECT
            }
            activeWeakObjectCount += 1
            if let recycled = freeWeakObjectSlots.popLast() {
                let idx = Int(recycled)
                let gen = weakObjectSlots[idx].generation
                weakObjectSlots[idx].target = targetPtr
                weakObjectSlots[idx].tag = tag
                weakObjectSlots[idx].occupied = true
                return WeakObjectHandle(slot: recycled, generation: gen)
            }
            let slotIdx = UInt32(weakObjectSlots.count)
            weakObjectSlots.append(WeakObjectSlot(target: targetPtr, tag: tag, generation: 1, occupied: true))
            return WeakObjectHandle(slot: slotIdx, generation: 1)
        }
    }

    public func lockWeakObject(_ handle: WeakObjectHandle) -> JSValue {
        withBoundary {
            let idx = Int(handle.slot)
            guard idx < weakObjectSlots.count else { return .undefined }
            let entry = weakObjectSlots[idx]
            guard entry.occupied && entry.generation == handle.generation && !entry.target.isNull else {
                return .undefined
            }
            return JSValue(raw: entry.tag | UInt64(entry.target.raw))
        }
    }

    public func releaseWeakObject(_ handle: WeakObjectHandle) {
        withBoundary {
            let idx = Int(handle.slot)
            guard idx < weakObjectSlots.count else { return }
            if weakObjectSlots[idx].occupied && weakObjectSlots[idx].generation == handle.generation {
                weakObjectSlots[idx].occupied = false
                weakObjectSlots[idx].target = .null
                var nextGen = weakObjectSlots[idx].generation &+ 1
                if nextGen == 0 { nextGen = 1 }
                weakObjectSlots[idx].generation = nextGen
                activeWeakObjectCount -= 1
                freeWeakObjectSlots.append(handle.slot)
            }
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
        if exc.isUndefined { return "undefined" }
        if exc.isNull { return "null" }
        if let b = exc.asBool { return b ? "true" : "false" }
        if let n = exc.asNumber { return Self.ecmaDoubleToString(n) }
        if let s = readString(exc) { return s }
        if isSymbolValue(exc) { return "Symbol(\(symbolDescription(exc) ?? ""))" }
        if isBigIntValue(exc) { return bigIntToString(exc, radix: 10) }
        if exc.isClosure { return "[Function]" }
        if exc.isObject, let ptr = exc.asPtr, !ptr.isNull {
            let raw = heap.rawPtr(ptr)
            let hdr = raw.load(as: ChCellHeader.self)
            if UInt32(hdr.kind) == CH_CELL_OBJECT {
                func readOwnString(_ key: String) -> String? {
                    let atom = internAtom(key)
                    guard let slot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atom) else { return nil }
                    let v: JSValue
                    if slot < hdr.aux {
                        let slots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                        v = heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                    } else {
                        let oc = raw.load(as: ChObjectCell.self)
                        guard oc.overflow != 0 else { return nil }
                        let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
                        let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                        v = heap.unpackSmallValue(SmallValue(raw: slots[(Int(slot) - Int(hdr.aux))]))
                    }
                    return readString(v)
                }
                let name = readOwnString("name") ?? ({ () -> String? in
                    let oc = raw.load(as: ChObjectCell.self)
                    if oc.proto != 0 {
                        let pRaw = heap.rawPtr(HeapPtr32(unchecked: oc.proto))
                        let pHdr = pRaw.load(as: ChCellHeader.self)
                        if UInt32(pHdr.kind) == CH_CELL_OBJECT {
                            func readProtoSlot(_ atomName: String) -> JSValue? {
                                guard let slot = shapes.lookupSlot(shapeId: pHdr.extra, atomId: internAtom(atomName)) else { return nil }
                                if slot < pHdr.aux {
                                    let slots = pRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
                                    return heap.unpackSmallValue(SmallValue(raw: slots[Int(slot)]))
                                }
                                let pOc = pRaw.load(as: ChObjectCell.self)
                                guard pOc.overflow != 0 else { return nil }
                                let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: pOc.overflow))
                                let ovf = ovfRaw.load(as: ChSmallValueArrayCell.self)
                                let ovIdx = (Int(slot) - Int(pHdr.aux))
                                guard ovIdx < Int(ovf.len) else { return nil }
                                let slots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                return heap.unpackSmallValue(SmallValue(raw: slots[ovIdx]))
                            }
                            if let nv = readProtoSlot("name"), let ns = readString(nv), !ns.isEmpty {
                                return ns
                            }
                            if let ctorV = readProtoSlot("constructor"), ctorV.isClosure, let cp = ctorV.asPtr, !cp.isNull {
                                let rawFnId = heap.rawPtr(cp).load(as: ChCellHeader.self).extra
                                if let (mod, localId) = resolveFunctionOrigin(rawFnId) {
                                    if localId >= 0 && localId < mod.functionCount {
                                        let fnName = mod.functionName(localId: localId)
                                        if !fnName.isEmpty && fnName != "<anonymous>" { return fnName }
                                    }
                                }
                            }
                        }
                    }
                    return nil
                })()
                let msg = readOwnString("message")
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
            if utf16.isEmpty { return atomTable.intern("") }
            return atomTable.intern(String(decoding: utf16, as: UTF16.self))
        }
    }

    public func jsiInternAtom(fromString val: JSValue) -> UInt32 {
        withBoundary {
            syncFromC()
            if val.isString, let ptr = val.asPtr, !ptr.isNull {
                let raw = heap.rawPtr(ptr)
                let hdr = raw.load(as: ChCellHeader.self)
                if (hdr.flags & UInt8(CH_FLAG_ASCII)) != 0 {
                    let len = Int(hdr.extra)
                    if UInt32(hdr.kind) == CH_CELL_STRING_INLINE {
                        let base = raw.advanced(by: MemoryLayout<ChStringInlineCell>.stride).assumingMemoryBound(to: UInt8.self)
                        return atomTable.internUTF8(UnsafeBufferPointer(start: base, count: len))
                    } else if UInt32(hdr.kind) == CH_CELL_STRING_EXT {
                        let ext = raw.load(as: ChStringExternalCell.self)
                        return atomTable.internUTF8(UnsafeBufferPointer(start: ext.ptr, count: len))
                    }
                }
            }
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
        let (st, val) = jsiCapture {
            // Fast path: plain CH_CELL_OBJECT whose prototype is null or default Object.prototype (no enumerable props)
            if objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull {
                let raw = heap.rawPtr(ptr)
                let hdr = raw.load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_OBJECT && !shapes.hasLazyProps(hdr.extra) {
                    let obj = raw.load(as: ChObjectCell.self)
                    let simpleProto: Bool
                    if obj.proto == 0 {
                        simpleProto = true
                    } else if obj.proto == objectProto.raw {
                        let pHdr = heap.rawPtr(objectProto).load(as: ChCellHeader.self)
                        simpleProto = shapes.orderedEntries(of: pHdr.extra, enumerableOnly: true).isEmpty
                    } else {
                        simpleProto = false
                    }
                    if simpleProto {
                        let entries = shapes.orderedEntries(of: hdr.extra, enumerableOnly: true)
                        var idxKeys: [(UInt32, String)] = []
                        var strKeys: [String] = []
                        strKeys.reserveCapacity(entries.count)
                        for entry in entries {
                            let name = atomName(entry.atomId)
                            if name.hasPrefix(JSVM.internalPrefix) || name.hasPrefix(JSVM.symPrefix) { continue }
                            if let first = name.utf8.first, first >= 0x30 && first <= 0x39,
                               let u = UInt32(name), u < UInt32.max, String(u) == name {
                                idxKeys.append((u, name))
                            } else {
                                strKeys.append(name)
                            }
                        }
                        if idxKeys.count > 1 { idxKeys.sort { $0.0 < $1.0 } }
                        let total = idxKeys.count + strKeys.count
                        let outArr = try allocArray(capacity: total, elementsKind: UInt16(CH_ELEM_PACKED_SV))
                        if total == 0 { return outArr }
                        let outIdx = pushTempRoot(outArr)
                        defer { popTempRoots(to: outIdx) }
                        var writePos = 0
                        @inline(__always)
                        func writeKey(_ keyStr: String) throws {
                            let sVal = try allocString(keyStr)
                            let sIdx = pushTempRoot(sVal)
                            syncFromC()
                            let sv = try heap.packSmallValue(tempRoot(at: sIdx), roots: self)
                            let arrPtr = tempRoot(at: outIdx).asPtr!
                            let arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                            let stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                            let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                            slots[writePos] = sv.raw
                            heap.writeBarrier(container: stPtr.raw, stored: sv)
                            writePos += 1
                            heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self).pointee.len = UInt32(writePos)
                            arrCell.pointee.header.extra = UInt32(writePos)
                            syncToC()
                            popTempRoots(to: sIdx)
                        }
                        for (_, k) in idxKeys { try writeKey(k) }
                        for k in strKeys { try writeKey(k) }
                        return tempRoot(at: outIdx)
                    }
                }
            }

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
                // Stop walking once we reach Object.prototype (none of its builtins are enumerable anyway)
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
        withBoundary {
            syncFromC()
            var cur = objVal
            var steps = 0
            while steps < 32 {
                guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else { return false }
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                let kind = UInt32(hdr.kind)
                if kind == CH_CELL_ARRAY { return true }
                if kind == CH_CELL_PROXY {
                    let px = heap.rawPtr(ptr).load(as: ChProxyCell.self)
                    if px.target == 0 { return false }
                    cur = .object(HeapPtr32(unchecked: px.target))
                    steps += 1
                    continue
                }
                return false
            }
            return false
        }
    }

    public func jsiIsFunction(_ objVal: JSValue) -> Bool {
        withBoundary {
            syncFromC()
            if objVal.isClosure { return true }
            var cur = objVal
            var steps = 0
            while steps < 32 {
                guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else { return false }
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                let kind = UInt32(hdr.kind)
                if kind == CH_CELL_NATIVE_FN { return true }
                if kind == CH_CELL_PROXY {
                    let px = heap.rawPtr(ptr).load(as: ChProxyCell.self)
                    if px.target == 0 { return false }
                    if (hdr.aux & 1) != 0 { return true } // proxy wrapping closure
                    cur = .object(HeapPtr32(unchecked: px.target))
                    steps += 1
                    continue
                }
                return false
            }
            return false
        }
    }

    public func jsiAllocArray(length: Int) -> (status: Int32, result: JSValue) {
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
        let (st, val) = jsiCapture {
            if arrVal.isObject, let ptr = arrVal.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_ARRAY {
                    return Int(hdr.extra)
                }
            }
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
            // Fast path for plain non-proxy ChArrayCell without overflow past 2^32 - 1
            if curArr.isObject, let ptr = curArr.asPtr, !ptr.isNull {
                let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
                if UInt32(hdr.kind) == CH_CELL_ARRAY &&
                    (hdr.flags & UInt8(CH_FLAG_ARRAY_HAS_PROPS | CH_FLAG_FROZEN | CH_FLAG_NON_EXTENSIBLE)) == 0 {
                    let curLen = Int(hdr.extra)
                    let addCount = elemRoots.count
                    let newLen = curLen + addCount
                    let ac0 = heap.rawPtr(ptr).load(as: ChArrayCell.self)
                    // The fast path appends at `length`, so the dense storage must have no gap before it.
                    if newLen <= JSVM.denseArrayLimit && ac0.storage != 0 && denseElementCount(ac0) == curLen {
                        if hdr.aux == UInt16(CH_ELEM_PACKED_SV) {
                            syncFromC()
                            var arrPtr = tempRoot(at: arrIdx).asPtr!
                            var arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                            var stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                            var sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                            let curCap = Int(sa.pointee.header.extra)
                            if newLen > curCap {
                                let newCap = max(curCap * 2, newLen)
                                let newSt = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
                                arrPtr = tempRoot(at: arrIdx).asPtr!
                                arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                                let oldSt = HeapPtr32(unchecked: arrCell.pointee.storage)
                                let oldLen = Int(heap.rawPtr(oldSt).load(as: ChSmallValueArrayCell.self).len)
                                let isOld = !heap.isInNursery(newSt.raw)
                                let nRaw = heap.rawPtr(newSt)
                                let nSa = nRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
                                nSa.pointee.header = ChCellHeader(
                                    kind: UInt8(CH_CELL_SV_ARRAY),
                                    flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                                    aux: 0,
                                    extra: UInt32(newCap)
                                )
                                nSa.pointee.len = UInt32(oldLen)
                                nSa.pointee.pad = 0
                                if oldLen > 0 {
                                    memcpy(
                                        nRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride),
                                        heap.rawPtr(oldSt).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride),
                                        oldLen * 4
                                    )
                                }
                                transferArrayStorageExpando(from: oldSt.raw, to: newSt.raw)
                                arrCell.pointee.storage = newSt.raw
                                heap.writeBarrier(container: arrPtr.raw, stored: .object(newSt))
                                stPtr = newSt
                                sa = nSa
                            }
                            var writeIdx = curLen
                            for rIdx in elemRoots {
                                let sv = try heap.packSmallValue(tempRoot(at: rIdx), roots: self)
                                arrPtr = tempRoot(at: arrIdx).asPtr!
                                arrCell = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                                stPtr = HeapPtr32(unchecked: arrCell.pointee.storage)
                                sa = heap.rawPtr(stPtr).assumingMemoryBound(to: ChSmallValueArrayCell.self)
                                let slots = heap.rawPtr(stPtr).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                                slots[writeIdx] = sv.raw
                                writeIdx += 1
                                sa.pointee.len = UInt32(writeIdx)
                                arrCell.pointee.header.extra = UInt32(writeIdx)
                                heap.writeBarrier(container: stPtr.raw, stored: sv)
                            }
                            syncToC()
                            return newLen
                        }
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
            guard shapes.isValidShapeId(shapeId) else { return (-1, false, false) }
            let lazy = shapes.hasLazyProps(shapeId)
            guard let slot = shapes.lookupSlot(shapeId: shapeId, atomId: atomId) else {
                return (-1, false, lazy)
            }
            let attrs = shapes.attrs(of: shapeId, atomId: atomId)
            return (Int32(slot), attrs.contains(.writable), lazy)
        }
    }

    public func jsiReadShapeEnumerableKeys(shapeId: UInt32) -> [UInt32]? {
        withBoundary {
            guard shapes.isValidShapeId(shapeId) else { return [] }
            if shapes.hasLazyProps(shapeId) { return nil }
            let entries = shapes.orderedEntries(of: shapeId, enumerableOnly: true)
            if entries.isEmpty { return [] }
            var idxKeys: [(UInt32, UInt32)] = []
            var strKeys: [UInt32] = []
            strKeys.reserveCapacity(entries.count)
            for entry in entries {
                let name = atomName(entry.atomId)
                if name.hasPrefix(JSVM.internalPrefix) || name.hasPrefix(JSVM.symPrefix) { continue }
                if let first = name.utf8.first, first >= 0x30 && first <= 0x39,
                   let u = UInt32(name), u < UInt32.max, String(u) == name {
                    idxKeys.append((u, entry.atomId))
                } else {
                    strKeys.append(entry.atomId)
                }
            }
            if idxKeys.count > 1 { idxKeys.sort { $0.0 < $1.0 } }
            if idxKeys.isEmpty { return strKeys }
            var out: [UInt32] = []
            out.reserveCapacity(idxKeys.count + strKeys.count)
            for (_, a) in idxKeys { out.append(a) }
            out.append(contentsOf: strKeys)
            return out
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
