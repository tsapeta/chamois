import CChamoisABI

/// Hashes of single functions, which connect native code to the functions of a different module.
///
/// An app contains AOT code that was compiled from one bundle and can run a newer bundle. The VM uses
/// the native code of a function when the new bundle has a function with the same hash
/// (`JSVM.registerAOTModule`).
// @ref LLP 0004#function-hashes -- everything that changes the native code of a function is in its hash
extension BytecodeModule {
    /// One hash for each function: the first 8 bytes of a SHA-256. A function that was not compiled
    /// yet (`lazyDesc`) has the hash 0.
    ///
    /// The hash is independent of the other functions of the module and of the order of the tables:
    /// names, strings, and literals go in as text, and a closure as its offset in the list of
    /// closures that this function creates. It has no names, positions, or type hints: native
    /// code reads the names and positions of the module that runs, and it checks the types.
    public func functionHashes() -> [UInt64] {
        var input = FunctionHashInput(module: self)
        return functions.map { fn in
            // Code that `verify` would reject has no hash either.
            guard fn.lazyDesc == nil, (try? input.setFunction(fn)) != nil else { return 0 }
            return input.hash
        }
    }
}

private struct FunctionHashInput {
    private struct InvalidOperand: Error {}

    /// Changes when the input of the hash changes, so that older hashes match nothing.
    private static let version: UInt32 = 1

    let module: BytecodeModule
    private var bytes: [UInt8] = []

    init(module: BytecodeModule) {
        self.module = module
    }

    var hash: UInt64 {
        var digest = [UInt8](repeating: 0, count: 32)
        ch_sha256(bytes, bytes.count, &digest)
        let hash = digest.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        return hash == 0 ? 1 : hash
    }

    private func element<T>(_ list: [T], _ index: Int) throws -> T {
        guard index < list.count else { throw InvalidOperand() }
        return list[index]
    }

    private func range<T>(_ list: [T], _ offset: UInt32, _ count: UInt16) throws -> ArraySlice<T> {
        guard Int(offset) + Int(count) <= list.count else { throw InvalidOperand() }
        return list[Int(offset)..<Int(offset) + Int(count)]
    }

    private mutating func append(_ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private mutating func append(_ value: Double) {
        let bits = value.isNaN ? CH_CANONICAL_NAN_BITS : value.bitPattern
        withUnsafeBytes(of: bits.littleEndian) { bytes.append(contentsOf: $0) }
    }

    private mutating func append(_ text: String) {
        append(UInt32(text.utf8.count))
        bytes.append(contentsOf: text.utf8)
    }

    /// What the code of a function depends on when it makes a closure of `fn`.
    private mutating func appendHeader(_ fn: FunctionBytecode) {
        append(UInt32(fn.numParams) | UInt32(fn.numUpvalues) << 16)
        append(UInt32(MappedBytecodeImage.FunctionFlags(fn).rawValue) | UInt32(fn.generatorKind) << 8 | UInt32(fn.formalLength) << 16)
    }

    private mutating func appendLiteral(_ packed: UInt32) throws {
        let kind = packed & 7
        let payload = Int(packed >> 3)
        append(kind)
        switch kind {
        case CH_LIT_DOUBLE: append(try element(module.literalDoubles, payload))
        case CH_LIT_STR_IDX: append(try element(module.strings, payload))
        default: append(packed)
        }
    }

    mutating func setFunction(_ fn: FunctionBytecode) throws {
        bytes.removeAll(keepingCapacity: true)
        append(Self.version)
        appendHeader(fn)
        append(UInt32(fn.numRegs) | UInt32(fn.numICs) << 16)
        append(UInt32(fn.consts.count))
        for value in fn.consts { append(value) }

        let code = fn.code
        var pc = 0
        while pc < code.count {
            let w = code[pc]
            let bx = Int(w >> 16)
            pc += 1
            switch w & 0xff {
            case UInt32(CH_OP_LOAD_STR.rawValue):
                append(w & 0xffff)
                append(try element(module.strings, bx))
            case UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_CALL_METHOD.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue):
                let ext = try element(code, pc)
                pc += 1
                append(w)
                append(ext >> 16)
                append(try element(module.atoms, Int(ext & 0xffff)))
            case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                append(w)
                appendHeader(try element(module.functions, Int(fn.closureBase) + bx))
            case UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                append(w & 0xffff)
                let object = try element(module.literalObjects, bx)
                append(UInt32(object.count) | UInt32(object.inlineCap) << 16 | UInt32(object.flags) << 24)
                for entry in try range(module.literalObjEntries, object.entryOffset, object.count) {
                    append(try element(module.atoms, Int(entry.atomIdx)))
                    try appendLiteral(entry.packed)
                }
            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                append(w & 0xffff)
                let array = try element(module.literalArrays, bx)
                append(UInt32(array.count) | UInt32(array.elemKind) << 16 | UInt32(array.flags) << 24)
                if UInt32(array.elemKind) == CH_ELEM_PACKED_DOUBLE {
                    for value in try range(module.literalDoubles, array.entryOffset, array.count) { append(value) }
                } else {
                    for packed in try range(module.literalArrEntries, array.entryOffset, array.count) { try appendLiteral(packed) }
                }
            case UInt32(CH_OP_SWITCH_INT.rawValue):
                // The value of the first case and the jumps.
                append(w)
                guard pc + 2 + bx <= code.count else { throw InvalidOperand() }
                for _ in 0..<(2 + bx) {
                    append(code[pc])
                    pc += 1
                }
            case UInt32(CH_OP_SWITCH_STR.rawValue):
                append(w)
                guard bx <= 12, pc + 1 + (2 << bx) <= code.count else { throw InvalidOperand() }
                append(code[pc])
                pc += 1
                for _ in 0..<(1 << bx) {
                    if code[pc] == .max {
                        append(code[pc])
                    } else {
                        append(try element(module.strings, Int(code[pc])))
                        append(code[pc + 1])
                    }
                    pc += 2
                }
            default:
                append(w)
            }
        }
    }
}
