import CChamoisABI

/// Static type hint captured from TypeScript annotations for AOT specialization.
/// Every AOT fast path guards these hints at runtime so untyped JS callers remain 100% sound.
public enum TypeHint: UInt8, Equatable, Sendable {
    case any = 0
    case number = 1
    case boolean = 2
    case string = 3
    case uint8Array = 4
    case int8Array = 5
    case uint8ClampedArray = 6
    case int16Array = 7
    case uint16Array = 8
    case int32Array = 9
    case uint32Array = 10
    case float32Array = 11
    case float64Array = 12

    /// Corresponding `CH_TA_*` kind when this hint refers to a numeric TypedArray.
    public var typedArrayKind: UInt16? {
        switch self {
        case .uint8Array: return UInt16(CH_TA_UINT8)
        case .int8Array: return UInt16(CH_TA_INT8)
        case .uint8ClampedArray: return UInt16(CH_TA_UINT8_CLAMPED)
        case .int16Array: return UInt16(CH_TA_INT16)
        case .uint16Array: return UInt16(CH_TA_UINT16)
        case .int32Array: return UInt16(CH_TA_INT32)
        case .uint32Array: return UInt16(CH_TA_UINT32)
        case .float32Array: return UInt16(CH_TA_FLOAT32)
        case .float64Array: return UInt16(CH_TA_FLOAT64)
        default: return nil
        }
    }
}

/// Optional parameter and return type hints captured on a function declaration/expression.
public struct FunctionTypeHints: Equatable, Sendable {
    public let params: [TypeHint]
    public let returnType: TypeHint

    public init(params: [TypeHint] = [], returnType: TypeHint = .any) {
        self.params = params
        self.returnType = returnType
    }

    public var isEmpty: Bool {
        returnType == .any && !params.contains(where: { $0 != .any })
    }
}

/// The source text of one function, as a part of a text that all functions of a module share. A copy for each
/// function would need the size of the text again for each level of nested functions.
/// @ref LLP 0007#source-text-of-functions -- one copy of the text for each module
@_spi(ChamoisInternal)
public struct SourceSlice: Sendable {
    public final class Text: Sendable {
        /// Has contiguous UTF-8 storage.
        public let string: String

        public init(_ string: String) {
            var string = string
            string.makeContiguousUTF8()
            self.string = string
        }
    }

    public let text: Text
    /// UTF-8 offsets.
    public let start: Int
    public let end: Int

    /// Returns nil when the range is not in the text.
    public init?(_ text: Text, start: Int, end: Int) {
        guard start >= 0, start <= end, end <= text.string.utf8.count else { return nil }
        self.text = text
        self.start = start
        self.end = end
    }

    /// Calls `body` with the UTF-8 bytes of the slice. The bytes are valid only during the call.
    public func withUTF8<R>(_ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        var string = text.string
        return try string.withUTF8 { try body(UnsafeBufferPointer(rebasing: $0[start..<end])) }
    }

    public var string: String { withUTF8 { String(decoding: $0, as: UTF8.self) } }
}

/// The parts of source texts that the functions of a module use, for a file: one range for each text.
@_spi(ChamoisInternal)
public struct SourceTextRanges {
    /// In the order of the first function that uses the text.
    public private(set) var ranges: [(text: SourceSlice.Text, start: Int, end: Int)] = []
    private var indexes: [ObjectIdentifier: Int] = [:]

    public init(_ functions: [FunctionBytecode]) {
        for case let slice? in functions.lazy.map(\.source) {
            if let i = indexes[ObjectIdentifier(slice.text)] {
                ranges[i].start = min(ranges[i].start, slice.start)
                ranges[i].end = max(ranges[i].end, slice.end)
            } else {
                indexes[ObjectIdentifier(slice.text)] = ranges.count
                ranges.append((slice.text, slice.start, slice.end))
            }
        }
    }

    /// The index of the text of a slice, and the offset of the slice in the range of that text.
    public func location(of slice: SourceSlice) -> (index: Int, offset: Int) {
        let index = indexes[ObjectIdentifier(slice.text)]!
        return (index, slice.start - ranges[index].start)
    }
}

/// Metadata for a top-level function skipped during `JSCompiler.compile(..., lazy: true)` and
/// compiled on first call inside `JSVM.prepareFunctionLocked`.
public struct LazyFunctionDesc: Equatable, Sendable {
    public let fnByteStart: UInt32
    public let fnByteEnd: UInt32
    public let startLine: UInt32
    public let startCol: UInt32
    public let endLine: UInt32
    public let isStrictEnclosing: Bool
    public let bodyHasUseStrict: Bool
    public let isFuncDecl: Bool
    public let isTypeScript: Bool
    public let debugStatements: Bool

    public init(
        fnByteStart: UInt32,
        fnByteEnd: UInt32,
        startLine: UInt32,
        startCol: UInt32,
        endLine: UInt32 = 0,
        isStrictEnclosing: Bool,
        bodyHasUseStrict: Bool,
        isFuncDecl: Bool,
        isTypeScript: Bool,
        debugStatements: Bool = false
    ) {
        self.fnByteStart = fnByteStart
        self.fnByteEnd = fnByteEnd
        self.startLine = startLine
        self.startCol = startCol
        self.endLine = endLine >= startLine ? endLine : startLine
        self.isStrictEnclosing = isStrictEnclosing
        self.bodyHasUseStrict = bodyHasUseStrict
        self.isFuncDecl = isFuncDecl
        self.isTypeScript = isTypeScript
        self.debugStatements = debugStatements
    }
}

/// Compiled function bytecode descriptor (immutable after compilation, executed in-place).
public struct FunctionBytecode: Sendable {
    public let name: String
    public let numRegs: UInt16
    public let numParams: UInt16
    public let formalLength: UInt16
    public let isStrict: Bool
    public let isClassConstructor: Bool
    public let isDerivedConstructor: Bool
    public let isTopLevel: Bool
    public let isNonConstructor: Bool
    public let hasNonSimpleParams: Bool
    /// `0` = normal, `1` = sync generator (`function*`), `2` = async generator (`async function*`).
    public let generatorKind: UInt8
    public let numUpvalues: UInt16
    public let numICs: UInt16
    public private(set) var code: [UInt32]
    public private(set) var consts: [Double]
    /// The source text of the function, for `Function.prototype.toString`. Not part of the content hash.
    public var sourceText: String? { source?.string }
    @_spi(ChamoisInternal) public var source: SourceSlice?
    /// The source positions of the statements, as an encoded `SourcePositionTable`, or empty when
    /// the function was compiled without them. They are not part of the module's content hash,
    /// so a module has the same static AOT library with and without them.
    public private(set) var positions: [UInt8]
    /// Cold encoded `DebugScopeTable` (local registers + closure upvalues) emitted when compiling
    /// with `debugStatements: true` or a `debugger` statement. Excluded from `contentHash` and
    /// cleared by `withoutSourcePositions()`.
    public private(set) var debugLocals: [UInt8]
    /// Optional TypeScript parameter type hints (parallel to `0..<numParams`, or empty for untyped JS).
    public let paramTypeHints: [TypeHint]
    /// Optional TypeScript return type hint (`.any` for untyped JS or unannotated functions).
    public let returnTypeHint: TypeHint
    /// The module-local id of the function that this function's first NEW_CLOSURE target has. The
    /// BX operand of NEW_CLOSURE is an offset from it, so a module can hold more than 65,536
    /// functions. The compiler orders the functions so that the closures each function creates
    /// have adjacent ids (`JSCompiler.orderFunctionsByCreator`).
    public private(set) var closureBase: UInt32 = 0
    /// Non-nil when this function's body was deferred during `lazy: true` compilation.
    public let lazyDesc: LazyFunctionDesc?

    public init(
        name: String,
        numRegs: UInt16,
        numParams: UInt16,
        formalLength: UInt16? = nil,
        isStrict: Bool = false,
        isClassConstructor: Bool = false,
        isDerivedConstructor: Bool = false,
        isTopLevel: Bool = false,
        isNonConstructor: Bool = false,
        hasNonSimpleParams: Bool = false,
        generatorKind: UInt8 = 0,
        numUpvalues: UInt16,
        numICs: UInt16,
        code: [UInt32],
        consts: [Double],
        sourceText: String? = nil,
        positions: [UInt8] = [],
        debugLocals: [UInt8] = [],
        paramTypeHints: [TypeHint] = [],
        returnTypeHint: TypeHint = .any,
        closureBase: UInt32 = 0,
        lazyDesc: LazyFunctionDesc? = nil
    ) {
        self.name = name
        self.numRegs = numRegs
        self.numParams = numParams
        self.formalLength = formalLength ?? numParams
        self.isStrict = isStrict
        self.isClassConstructor = isClassConstructor
        self.isDerivedConstructor = isDerivedConstructor
        self.isTopLevel = isTopLevel
        self.isNonConstructor = isNonConstructor
        self.hasNonSimpleParams = hasNonSimpleParams
        self.generatorKind = generatorKind
        self.numUpvalues = numUpvalues
        self.numICs = numICs
        self.code = code
        self.consts = consts
        self.source = sourceText.flatMap { SourceSlice(SourceSlice.Text($0), start: 0, end: $0.utf8.count) }
        self.positions = positions
        self.debugLocals = debugLocals
        self.paramTypeHints = paramTypeHints
        self.returnTypeHint = returnTypeHint
        self.closureBase = closureBase
        self.lazyDesc = lazyDesc
    }

    /// This function without its code and constants (see `BytecodeModule.withoutCode`).
    public func withoutCode() -> FunctionBytecode {
        var copy = self
        copy.code = []
        copy.consts = []
        return copy
    }

    /// This function without its source positions or local-variable debug table (see
    /// `BytecodeModule.withoutSourcePositions`).
    public func withoutSourcePositions() -> FunctionBytecode {
        var copy = self
        copy.positions = []
        copy.debugLocals = []
        return copy
    }

    public func withClosureBase(_ base: UInt32) -> FunctionBytecode {
        var copy = self
        copy.closureBase = base
        return copy
    }
}

/// 8-byte constant object literal entry inside a module's literal template table (`CHBCLIT\x02`).
public struct LiteralObjEntry: Hashable, Sendable {
    public let atomIdx: UInt32
    /// Low 3 bits = `CH_LIT_*` kind; upper 29 bits = payload. When kind == `CH_LIT_SMI`, equals `SmallValue`.
    public let packed: UInt32

    public init(atomIdx: UInt32, packed: UInt32) {
        self.atomIdx = atomIdx
        self.packed = packed
    }
}

/// 8-byte constant object literal template descriptor (`CH_OP_NEW_OBJ_BUF`).
public struct LiteralObjectDesc: Hashable, Sendable {
    public let entryOffset: UInt32
    public let count: UInt16
    public let inlineCap: UInt8
    public let flags: UInt8

    public init(entryOffset: UInt32, count: UInt16, inlineCap: UInt8, flags: UInt8 = 0) {
        self.entryOffset = entryOffset
        self.count = count
        self.inlineCap = inlineCap
        self.flags = flags
    }
}

/// 8-byte constant array literal template descriptor (`CH_OP_NEW_ARR_BUF`).
public struct LiteralArrayDesc: Hashable, Sendable {
    public let entryOffset: UInt32
    public let count: UInt16
    public let elemKind: UInt8
    public let flags: UInt8

    public init(entryOffset: UInt32, count: UInt16, elemKind: UInt8, flags: UInt8 = 0) {
        self.entryOffset = entryOffset
        self.count = count
        self.elemKind = elemKind
        self.flags = flags
    }
}

/// Complete compiled bytecode module (`.chbc`), shippable AOT without any parser.
public struct BytecodeModule: Sendable {
    public let functions: [FunctionBytecode]
    public let strings: [String]
    public let atoms: [String]
    public let entryFunctionId: UInt32
    public let contentHash: UInt64
    public let literalObjects: [LiteralObjectDesc]
    public let literalArrays: [LiteralArrayDesc]
    public let literalObjEntries: [LiteralObjEntry]
    public let literalArrEntries: [UInt32]
    public let literalDoubles: [Double]
    /// Original UTF-8 source retained when one or more functions carry a `LazyFunctionDesc`.
    public let lazySource: String?

    public init(
        functions: [FunctionBytecode],
        strings: [String],
        atoms: [String],
        entryFunctionId: UInt32 = 0,
        literalObjects: [LiteralObjectDesc] = [],
        literalArrays: [LiteralArrayDesc] = [],
        literalObjEntries: [LiteralObjEntry] = [],
        literalArrEntries: [UInt32] = [],
        literalDoubles: [Double] = [],
        lazySource: String? = nil
    ) {
        self.functions = functions
        self.strings = strings
        self.atoms = atoms
        self.entryFunctionId = entryFunctionId
        self.literalObjects = literalObjects
        self.literalArrays = literalArrays
        self.literalObjEntries = literalObjEntries
        self.literalArrEntries = literalArrEntries
        self.literalDoubles = literalDoubles
        self.lazySource = lazySource
        self.contentHash = BytecodeModule.computeHash(
            functions: functions,
            strings: strings,
            atoms: atoms,
            entryFunctionId: entryFunctionId,
            literalObjects: literalObjects,
            literalArrays: literalArrays,
            literalObjEntries: literalObjEntries,
            literalArrEntries: literalArrEntries,
            literalDoubles: literalDoubles
        )
    }

    /// For a module read from a `.chbc` file, which stores the hash that the compiler computed.
    init(
        functions: [FunctionBytecode],
        strings: [String],
        atoms: [String],
        entryFunctionId: UInt32,
        contentHash: UInt64,
        literalObjects: [LiteralObjectDesc] = [],
        literalArrays: [LiteralArrayDesc] = [],
        literalObjEntries: [LiteralObjEntry] = [],
        literalArrEntries: [UInt32] = [],
        literalDoubles: [Double] = [],
        lazySource: String? = nil
    ) {
        self.functions = functions
        self.strings = strings
        self.atoms = atoms
        self.entryFunctionId = entryFunctionId
        self.contentHash = contentHash
        self.literalObjects = literalObjects
        self.literalArrays = literalArrays
        self.literalObjEntries = literalObjEntries
        self.literalArrEntries = literalArrEntries
        self.literalDoubles = literalDoubles
        self.lazySource = lazySource
    }

    /// This module without the source positions of its functions. Its `.chbc` file has no debug
    /// section, so it is smaller, and stack traces give function names without lines. The content
    /// hash does not cover the positions, so it stays the same.
    public func withoutSourcePositions() -> BytecodeModule {
        BytecodeModule(
            functions: functions.map { $0.withoutSourcePositions() }, strings: strings, atoms: atoms,
            entryFunctionId: entryFunctionId, contentHash: contentHash,
            literalObjects: literalObjects, literalArrays: literalArrays,
            literalObjEntries: literalObjEntries, literalArrEntries: literalArrEntries,
            literalDoubles: literalDoubles,
            lazySource: lazySource)
    }

    /// This module without the source text of its functions: `Function.prototype.toString` then gives
    /// `function name() { [native code] }`. A module with lazy functions keeps the text that it compiles later.
    @_spi(ChamoisInternal)
    public func withoutSourceText() -> BytecodeModule {
        var functions = functions
        for i in functions.indices { functions[i].source = nil }
        return BytecodeModule(
            functions: functions, strings: strings, atoms: atoms,
            entryFunctionId: entryFunctionId, contentHash: contentHash,
            literalObjects: literalObjects, literalArrays: literalArrays,
            literalObjEntries: literalObjEntries, literalArrEntries: literalArrEntries,
            literalDoubles: literalDoubles,
            lazySource: lazySource)
    }

    /// This module without the code and constants of its functions. The rest (function names and
    /// flags, strings, atoms, the content hash) stays. `JSVM.loadModule` copies the code and the
    /// constants into its own buffers and keeps only this copy, so the arrays of a module read from
    /// a file are freed after the load.
    public func withoutCode() -> BytecodeModule {
        BytecodeModule(
            functions: functions.map { $0.withoutCode() }, strings: strings, atoms: atoms,
            entryFunctionId: entryFunctionId, contentHash: contentHash,
            literalObjects: literalObjects, literalArrays: literalArrays,
            literalObjEntries: literalObjEntries, literalArrEntries: literalArrEntries,
            literalDoubles: literalDoubles,
            lazySource: lazySource)
    }

    /// Lightweight per-function verifier (can be called lazily on first invocation or ahead of AOT).
    public func verifyFunction(id: Int) throws {
        guard id >= 0 && id < functions.count else {
            throw BytecodeVerifyError.invalidFunctionId(id)
        }
        let fn = functions[id]
        try fn.code.withUnsafeBufferPointer { codeBuf in
            try Self.verifyFunctionCode(
                name: { fn.name },
                code: codeBuf.baseAddress,
                codeLen: codeBuf.count,
                numRegs: fn.numRegs,
                numParams: fn.numParams,
                constCount: fn.consts.count,
                stringCount: strings.count,
                atomCount: atoms.count,
                functionCount: functions.count,
                numICs: fn.numICs,
                closureBase: fn.closureBase,
                litObjCount: literalObjects.count,
                litArrCount: literalArrays.count
            )
        }
    }

    /// Verifies a raw canonical bytecode slice in place with zero allocations.
    /// When `onAtom` is provided, invokes it for every module-local atom operand referenced by the
    /// function, enabling single-pass lazy verification + lazy atom interning on first run.
    public static func verifyFunctionCode(
        name: () -> String,
        code: UnsafePointer<UInt32>?,
        codeLen: Int,
        numRegs: UInt16,
        numParams: UInt16,
        constCount: Int,
        stringCount: Int,
        atomCount: Int,
        functionCount: Int,
        numICs: UInt16,
        closureBase: UInt32,
        litObjCount: Int = 0,
        litArrCount: Int = 0,
        onAtom: ((Int) -> Void)? = nil
    ) throws {
        guard numRegs >= numParams else {
            throw BytecodeVerifyError.invalidRegisterCount(name())
        }
        guard codeLen > 0, let code else { return }
        var pc = 0
        while pc < codeLen {
            let w = code[pc]
            let op = w & 0xff
            guard op < UInt32(CH_OP_COUNT.rawValue) else {
                throw BytecodeVerifyError.invalidOpcode(name(), pc, op)
            }
            let a = Int((w >> 8) & 0xff)
            let b = Int((w >> 16) & 0xff)
            let c = Int((w >> 24) & 0xff)
            let bx = Int(w >> 16)
            let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))

            @inline(__always)
            func checkReg(_ r: Int) throws {
                guard r < Int(numRegs) else {
                    throw BytecodeVerifyError.registerOutOfBounds(name(), pc, r, Int(numRegs))
                }
            }

            switch op {
            case UInt32(CH_OP_LOAD_CONST.rawValue):
                try checkReg(a)
                guard bx < constCount else {
                    throw BytecodeVerifyError.constOutOfBounds(name(), pc, bx)
                }
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                 UInt32(CH_OP_LOAD_THIS.rawValue),
                 UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue),
                 UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
                try checkReg(a)
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                try checkReg(a)
                try checkReg(b)
            case UInt32(CH_OP_LOAD_STR.rawValue):
                try checkReg(a)
                guard bx < stringCount else {
                    throw BytecodeVerifyError.stringOutOfBounds(name(), pc, bx)
                }
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_GET_LENGTH.rawValue),
                 UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_NEW_CELL.rawValue),
                 UInt32(CH_OP_LOAD_CELL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue),
                 UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_SET_PROTO.rawValue):
                try checkReg(a)
                try checkReg(b)
            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                 UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                 UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                 UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                 UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_LT.rawValue),
                 UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                 UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                 UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                 UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                 UInt32(CH_OP_SET_ELEM.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue),
                 UInt32(CH_OP_SUPER_INIT.rawValue):
                try checkReg(a)
                try checkReg(b)
                try checkReg(c)
            case UInt32(CH_OP_JMP.rawValue):
                let target = pc + 1 + sbx
                guard target >= 0 && target < codeLen else {
                    throw BytecodeVerifyError.jumpOutOfBounds(name(), pc, target)
                }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue):
                try checkReg(a)
                let target = pc + 1 + sbx
                guard target >= 0 && target < codeLen else {
                    throw BytecodeVerifyError.jumpOutOfBounds(name(), pc, target)
                }
            case UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_SET_PROP.rawValue):
                try checkReg(a)
                try checkReg(b)
                pc += 1
                guard pc < codeLen else {
                    throw BytecodeVerifyError.truncatedInstruction(name(), pc - 1)
                }
                let ext = code[pc]
                let atomIdx = Int(ext & 0xffff)
                let icIdx = Int(ext >> 16)
                guard atomIdx < atomCount else {
                    throw BytecodeVerifyError.atomOutOfBounds(name(), pc - 1, atomIdx)
                }
                guard icIdx < Int(numICs) else {
                    throw BytecodeVerifyError.icOutOfBounds(name(), pc - 1, icIdx)
                }
                onAtom?(atomIdx)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                try checkReg(a)
                try checkReg(b)
                if c > 0 { try checkReg(b + c) }
                pc += 1
                guard pc < codeLen else {
                    throw BytecodeVerifyError.truncatedInstruction(name(), pc - 1)
                }
                let ext = code[pc]
                let atomIdx = Int(ext & 0xffff)
                let icIdx = Int(ext >> 16)
                guard atomIdx < atomCount else {
                    throw BytecodeVerifyError.atomOutOfBounds(name(), pc - 1, atomIdx)
                }
                guard icIdx < Int(numICs) else {
                    throw BytecodeVerifyError.icOutOfBounds(name(), pc - 1, icIdx)
                }
                onAtom?(atomIdx)
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CONSTRUCT.rawValue):
                try checkReg(a)
                try checkReg(b)
                if c > 0 { try checkReg(b + c) }
            case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                try checkReg(a)
                try checkReg(b)
                try checkReg(b + 1 + c)
            case UInt32(CH_OP_SWITCH_INT.rawValue):
                try checkReg(a)
                let range = bx
                guard range >= 4 && range <= 1024 else {
                    throw BytecodeVerifyError.invalidOpcode(name(), pc, op)
                }
                let totalWords = 3 + range
                guard pc + totalWords <= codeLen else {
                    throw BytecodeVerifyError.truncatedInstruction(name(), pc)
                }
                let basePc = pc + totalWords
                let defRel = Int(Int32(bitPattern: code[pc + 2]))
                guard defRel >= 0 && basePc + defRel < codeLen else {
                    throw BytecodeVerifyError.jumpOutOfBounds(name(), pc, basePc + defRel)
                }
                for i in 0..<range {
                    let rel = Int(Int32(bitPattern: code[pc + 3 + i]))
                    guard rel >= 0 && basePc + rel < codeLen else {
                        throw BytecodeVerifyError.jumpOutOfBounds(name(), pc, basePc + rel)
                    }
                }
                pc += totalWords - 1
            case UInt32(CH_OP_SWITCH_STR.rawValue):
                try checkReg(a)
                let log2Sz = bx
                guard log2Sz >= 3 && log2Sz <= 12 else {
                    throw BytecodeVerifyError.invalidOpcode(name(), pc, op)
                }
                let size = 1 << log2Sz
                let totalWords = 2 + 2 * size
                guard pc + totalWords <= codeLen else {
                    throw BytecodeVerifyError.truncatedInstruction(name(), pc)
                }
                let basePc = pc + totalWords
                let defRel = Int(Int32(bitPattern: code[pc + 1]))
                guard defRel >= 0 && basePc + defRel < codeLen else {
                    throw BytecodeVerifyError.jumpOutOfBounds(name(), pc, basePc + defRel)
                }
                var hasEmpty = false
                for i in 0..<size {
                    let strIdx = code[pc + 2 + 2 * i]
                    if strIdx == 0xFFFF_FFFF {
                        hasEmpty = true
                    } else {
                        guard Int(strIdx) < stringCount else {
                            throw BytecodeVerifyError.stringOutOfBounds(name(), pc, Int(strIdx))
                        }
                        let rel = Int(Int32(bitPattern: code[pc + 2 + 2 * i + 1]))
                        guard rel >= 0 && basePc + rel < codeLen else {
                            throw BytecodeVerifyError.jumpOutOfBounds(name(), pc, basePc + rel)
                        }
                    }
                }
                guard hasEmpty else {
                    throw BytecodeVerifyError.invalidOpcode(name(), pc, op)
                }
                pc += totalWords - 1
            case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                try checkReg(a)
                guard Int(closureBase) + bx < functionCount else {
                    throw BytecodeVerifyError.invalidFunctionId(Int(closureBase) + bx)
                }
            case UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                try checkReg(a)
                guard bx < litObjCount else {
                    throw BytecodeVerifyError.literalTemplateOutOfBounds(name(), pc, bx)
                }
            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                try checkReg(a)
                guard bx < litArrCount else {
                    throw BytecodeVerifyError.literalTemplateOutOfBounds(name(), pc, bx)
                }
            case UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue):
                try checkReg(a)
                pc += 1
                guard pc < codeLen else {
                    throw BytecodeVerifyError.truncatedInstruction(name(), pc - 1)
                }
                let ext = code[pc]
                let atomIdx = Int(ext & 0xffff)
                let icIdx = Int(ext >> 16)
                guard atomIdx < atomCount else {
                    throw BytecodeVerifyError.atomOutOfBounds(name(), pc - 1, atomIdx)
                }
                guard icIdx < Int(numICs) else {
                    throw BytecodeVerifyError.icOutOfBounds(name(), pc - 1, icIdx)
                }
                onAtom?(atomIdx)
            default:
                break
            }
            pc += 1
        }
    }

    private static func computeHash(
        functions: [FunctionBytecode],
        strings: [String],
        atoms: [String],
        entryFunctionId: UInt32,
        literalObjects: [LiteralObjectDesc],
        literalArrays: [LiteralArrayDesc],
        literalObjEntries: [LiteralObjEntry],
        literalArrEntries: [UInt32],
        literalDoubles: [Double]
    ) -> UInt64 {
        var bytes: [UInt8] = []
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }
        appendU32(entryFunctionId)
        appendU32(UInt32(functions.count))
        for fn in functions {
            appendU32(UInt32(fn.numRegs))
            appendU32(UInt32(fn.numParams))
            let fnFlags: UInt32 = (fn.isStrict ? 1 : 0)
                | (fn.isClassConstructor ? 2 : 0)
                | (fn.isNonConstructor ? 4 : 0)
                | (fn.hasNonSimpleParams ? 8 : 0)
                | (UInt32(fn.generatorKind) << 4)
                | (fn.isDerivedConstructor ? 64 : 0)
                | (fn.isTopLevel ? 128 : 0)
            appendU32(fnFlags)
            appendU32(fn.closureBase)
            appendU32(UInt32(fn.code.count))
            for w in fn.code { appendU32(w) }
            for d in fn.consts {
                let bits = d.bitPattern
                appendU32(UInt32(truncatingIfNeeded: bits))
                appendU32(UInt32(truncatingIfNeeded: bits >> 32))
            }
        }
        for s in strings { bytes.append(contentsOf: s.utf8); bytes.append(0) }
        for a in atoms { bytes.append(contentsOf: a.utf8); bytes.append(0) }
        if !literalObjects.isEmpty || !literalArrays.isEmpty {
            appendU32(0x4C49_5432)
            appendU32(UInt32(literalObjects.count))
            appendU32(UInt32(literalArrays.count))
            appendU32(UInt32(literalObjEntries.count))
            appendU32(UInt32(literalArrEntries.count))
            appendU32(UInt32(literalDoubles.count))
            for o in literalObjects {
                appendU32(o.entryOffset)
                appendU32(UInt32(o.count) | (UInt32(o.inlineCap) << 16) | (UInt32(o.flags) << 24))
            }
            for a in literalArrays {
                appendU32(a.entryOffset)
                appendU32(UInt32(a.count) | (UInt32(a.elemKind) << 16) | (UInt32(a.flags) << 24))
            }
            for e in literalObjEntries {
                appendU32(e.atomIdx)
                appendU32(e.packed)
            }
            for p in literalArrEntries {
                appendU32(p)
            }
            for d in literalDoubles {
                let bits = d.isNaN ? CH_CANONICAL_NAN_BITS : d.bitPattern
                appendU32(UInt32(truncatingIfNeeded: bits))
                appendU32(UInt32(truncatingIfNeeded: bits >> 32))
            }
        }
        return fnv1a64(bytes)
    }
}

public enum BytecodeVerifyError: Error, Equatable {
    case invalidFunctionId(Int)
    case invalidRegisterCount(String)
    case invalidOpcode(String, Int, UInt32)
    case registerOutOfBounds(String, Int, Int, Int)
    case constOutOfBounds(String, Int, Int)
    case stringOutOfBounds(String, Int, Int)
    case atomOutOfBounds(String, Int, Int)
    case icOutOfBounds(String, Int, Int)
    case jumpOutOfBounds(String, Int, Int)
    case truncatedInstruction(String, Int)
    case literalTemplateOutOfBounds(String, Int, Int)
}

// The same text that Swift makes from reflection metadata, which the engine library for React Native does not have.
extension BytecodeVerifyError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidFunctionId(let id): return "invalidFunctionId(\(id))"
        case .invalidRegisterCount(let name): return "invalidRegisterCount(\(name.debugDescription))"
        case .invalidOpcode(let name, let pc, let word): return "invalidOpcode(\(name.debugDescription), \(pc), \(word))"
        case .registerOutOfBounds(let name, let pc, let reg, let count):
            return "registerOutOfBounds(\(name.debugDescription), \(pc), \(reg), \(count))"
        case .constOutOfBounds(let name, let pc, let index): return "constOutOfBounds(\(name.debugDescription), \(pc), \(index))"
        case .stringOutOfBounds(let name, let pc, let index): return "stringOutOfBounds(\(name.debugDescription), \(pc), \(index))"
        case .atomOutOfBounds(let name, let pc, let index): return "atomOutOfBounds(\(name.debugDescription), \(pc), \(index))"
        case .icOutOfBounds(let name, let pc, let index): return "icOutOfBounds(\(name.debugDescription), \(pc), \(index))"
        case .jumpOutOfBounds(let name, let pc, let target): return "jumpOutOfBounds(\(name.debugDescription), \(pc), \(target))"
        case .truncatedInstruction(let name, let pc): return "truncatedInstruction(\(name.debugDescription), \(pc))"
        case .literalTemplateOutOfBounds(let name, let pc, let index):
            return "literalTemplateOutOfBounds(\(name.debugDescription), \(pc), \(index))"
        }
    }
}

/// Helper constructors for packing 32-bit Chamois bytecode instructions.
public enum Insn {
    @inline(__always)
    public static func abc(_ op: ChOpcode, a: UInt8 = 0, b: UInt8 = 0, c: UInt8 = 0) -> UInt32 {
        UInt32(op.rawValue) | (UInt32(a) << 8) | (UInt32(b) << 16) | (UInt32(c) << 24)
    }

    @inline(__always)
    public static func abx(_ op: ChOpcode, a: UInt8 = 0, bx: UInt16) -> UInt32 {
        UInt32(op.rawValue) | (UInt32(a) << 8) | (UInt32(bx) << 16)
    }

    @inline(__always)
    public static func asbx(_ op: ChOpcode, a: UInt8 = 0, sbx: Int16) -> UInt32 {
        UInt32(op.rawValue) | (UInt32(a) << 8) | (UInt32(UInt16(bitPattern: sbx)) << 16)
    }

    @inline(__always)
    public static func propExt(atomId: UInt16, icIdx: UInt16) -> UInt32 {
        UInt32(atomId) | (UInt32(icIdx) << 16)
    }
}
