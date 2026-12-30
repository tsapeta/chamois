import CChamoisABI
import ChamoisCore

/// A bytecode module in a new order, for native code that attaches to single functions of a bundle.
///
/// Native code contains the indexes of functions, atoms, strings, and literals as constants. An update
/// of the bundle changes these indexes. So this native code uses tables of its own: the compiled
/// functions come first, and the names, strings, and literals that they use come first. `image` is
/// this first part as a `.chbc` file, which the AOT library contains. The VM uses the tables of the
/// image and finds the functions in the running bundle with `functionHashes`.
// @ref LLP 0004#linked-aot -- native code reads the tables of its own image, never those of the bundle
struct LinkedModule {
    /// All functions of the source module in the new order. Their `closureBase` values are still ids of
    /// the source module: `closureTargets` translates them.
    let module: BytecodeModule
    /// The ids `0 ..< compiledCount` of `module` are the compiled functions.
    let compiledCount: Int
    let closureTargets: ClosureTargets
    /// The ids that the compiled functions have in the source module.
    let sourceFunctions: [Int]
    /// The number of functions with the same hash and a smaller id in the source module, for each compiled function.
    let hashRanks: [Int]
    /// The compiled functions with their tables, as a `.chbc` file.
    let image: [UInt8]
    let atomCount: Int
    let stringCount: Int

    init(_ source: BytecodeModule, compiled: [Bool]) throws {
        let hashes = source.functionHashes()
        var rankByHash: [UInt64: Int] = [:]
        var ranks: [Int] = []
        ranks.reserveCapacity(hashes.count)
        for hash in hashes {
            ranks.append(rankByHash[hash, default: 0])
            rankByHash[hash, default: 0] += 1
        }

        // A function without a hash cannot be found in a bundle.
        let selected = source.functions.indices.filter { compiled[$0] && hashes[$0] != 0 }
        let isSelected = Set(selected)
        let order = selected + source.functions.indices.filter { !isSelected.contains($0) }
        var newIds = Array(repeating: 0, count: order.count)
        for (newId, sourceId) in order.enumerated() { newIds[sourceId] = newId }

        var tables = Tables(source)
        var functions: [FunctionBytecode] = []
        functions.reserveCapacity(order.count)
        for sourceId in selected {
            functions.append(source.functions[sourceId].with(code: try tables.renumber(source.functions[sourceId].code)))
        }
        let imageModule = tables.module(functions: functions.map { $0.withoutDescription() })
        self.atomCount = imageModule.atoms.count
        self.stringCount = imageModule.strings.count
        self.image = imageModule.serialized(functionHashes: selected.map { hashes[$0] })

        for sourceId in order.dropFirst(selected.count) {
            functions.append(source.functions[sourceId].with(code: try tables.renumber(source.functions[sourceId].code)))
        }
        self.module = tables.module(functions: functions, entryFunctionId: newIds.isEmpty ? 0 : newIds[Int(source.entryFunctionId)])
        self.compiledCount = selected.count
        self.closureTargets = ClosureTargets(newIds: newIds)
        self.sourceFunctions = selected
        self.hashRanks = selected.map { ranks[$0] }
    }

    /// The definitions of the image and of `ChAotLinkInfo` for the generated C code.
    func emitLinkInfo(prefix: String, into out: inout String) {
        func emitTable<T: BinaryInteger>(_ type: String, _ name: String, _ values: [T], suffix: String) {
            out += "static const \(type) \(prefix)_\(name)[\(max(values.count, 1))] = {"
            if values.isEmpty { out += "0" }
            for (i, value) in values.enumerated() {
                if i % 8 == 0 { out += "\n    " }
                out += suffix.isEmpty ? "\(value)," : "0x\(String(value, radix: 16))\(suffix),"
            }
            out += "\n};\n\n"
        }
        let words = image.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 8).map { UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self)) }
        }
        emitTable("uint64_t", "image", words, suffix: "ull")
        emitTable("uint32_t", "source_functions", sourceFunctions, suffix: "")
        emitTable("uint32_t", "hash_ranks", hashRanks, suffix: "")
        out += "static const ChAotLinkInfo \(prefix)_link = {\n"
        out += "    \(prefix)_image,\n"
        out += "    \(image.count)u,\n"
        out += "    \(module.functions.count)u,\n"
        out += "    \(prefix)_source_functions,\n"
        out += "    \(prefix)_hash_ranks\n"
        out += "};\n\n"
    }
}

/// The function that a `NEW_CLOSURE` instruction makes a closure of.
struct ClosureTargets {
    /// The new id for each function id of the source module of a `LinkedModule`, or nil for a module in its own order.
    let newIds: [Int]?

    /// True when the ids of functions in the generated code are not those of the module that runs.
    var isLinked: Bool { newIds != nil }

    func id(_ fn: FunctionBytecode, _ bx: Int) -> Int {
        let id = Int(fn.closureBase) + bx
        guard let newIds, id < newIds.count else { return id }
        return newIds[id]
    }
}

private extension FunctionBytecode {
    func with(code: [UInt32]) -> FunctionBytecode {
        FunctionBytecode(
            name: name, numRegs: numRegs, numParams: numParams, formalLength: formalLength,
            isStrict: isStrict, isClassConstructor: isClassConstructor, isDerivedConstructor: isDerivedConstructor,
            isTopLevel: isTopLevel, isNonConstructor: isNonConstructor, hasNonSimpleParams: hasNonSimpleParams,
            generatorKind: generatorKind, numUpvalues: numUpvalues, numICs: numICs, code: code, consts: consts,
            paramTypeHints: paramTypeHints, returnTypeHint: returnTypeHint, closureBase: closureBase, lazyDesc: lazyDesc
        )
    }

    /// The function without its name and type hints, and without `closureBase`, which the image cannot know.
    func withoutDescription() -> FunctionBytecode {
        FunctionBytecode(
            name: "", numRegs: numRegs, numParams: numParams, formalLength: formalLength,
            isStrict: isStrict, isClassConstructor: isClassConstructor, isDerivedConstructor: isDerivedConstructor,
            isTopLevel: isTopLevel, isNonConstructor: isNonConstructor, hasNonSimpleParams: hasNonSimpleParams,
            generatorKind: generatorKind, numUpvalues: numUpvalues, numICs: numICs, code: code, consts: consts
        )
    }
}

/// The names, strings, and literals of a module in the order in which the code uses them.
private struct Tables {
    private struct Table<Element> {
        private let source: [Element]
        private var newIndexes: [Int?]
        private(set) var elements: [Element] = []

        init(_ source: [Element]) {
            self.source = source
            self.newIndexes = Array(repeating: nil, count: source.count)
        }

        func newIndex(_ index: Int) -> Int? { newIndexes[index] }

        mutating func add(_ index: Int, _ element: (Element) throws -> Element) rethrows -> Int {
            if let existing = newIndexes[index] { return existing }
            let new = elements.count
            newIndexes[index] = new
            elements.append(try element(source[index]))
            return new
        }

        mutating func add(_ index: Int) -> Int { add(index) { $0 } }
    }

    private let source: BytecodeModule
    private var atoms: Table<String>
    private var strings: Table<String>
    private var objects: Table<LiteralObjectDesc>
    private var arrays: Table<LiteralArrayDesc>
    // The strings in the entries of literals have the indexes of the source module until `module` makes the tables.
    private var objectEntries: [LiteralObjEntry] = []
    private var arrayEntries: [UInt32] = []
    private var doubles: [Double] = []

    init(_ source: BytecodeModule) {
        self.source = source
        self.atoms = Table(source.atoms)
        self.strings = Table(source.strings)
        self.objects = Table(source.literalObjects)
        self.arrays = Table(source.literalArrays)
    }

    /// A module with the tables that the code so far used.
    /// @ref LLP 0007#constant-literal-buffers -- the strings that only literals contain come last, because LOAD_STR has a 16-bit index
    func module(functions: [FunctionBytecode], entryFunctionId: Int = 0) -> BytecodeModule {
        var strings = self.strings
        func place(_ packed: UInt32) -> UInt32 {
            packed & 7 == CH_LIT_STR_IDX ? UInt32(strings.add(Int(packed >> 3))) << 3 | CH_LIT_STR_IDX : packed
        }
        let objectEntries = objectEntries.map { LiteralObjEntry(atomIdx: $0.atomIdx, packed: place($0.packed)) }
        let arrayEntries = arrayEntries.map { place($0) }
        return BytecodeModule(
            functions: functions,
            strings: strings.elements,
            atoms: atoms.elements,
            entryFunctionId: UInt32(entryFunctionId),
            literalObjects: objects.elements,
            literalArrays: arrays.elements,
            literalObjEntries: objectEntries,
            literalArrEntries: arrayEntries,
            literalDoubles: doubles,
            lazySource: functions.contains { $0.lazyDesc != nil } ? source.lazySource : nil
        )
    }

    private mutating func renumberLiteral(_ packed: UInt32) -> UInt32 {
        let index = Int(packed >> 3)
        switch packed & 7 {
        case CH_LIT_DOUBLE:
            doubles.append(source.literalDoubles[index])
            return UInt32(doubles.count - 1) << 3 | CH_LIT_DOUBLE
        default:
            return packed
        }
    }

    private mutating func object(_ index: Int) -> Int {
        if let existing = objects.newIndex(index) { return existing }
        let desc = source.literalObjects[index]
        let entries = source.literalObjEntries[Int(desc.entryOffset)..<Int(desc.entryOffset) + Int(desc.count)].map {
            LiteralObjEntry(atomIdx: UInt32(atoms.add(Int($0.atomIdx))), packed: renumberLiteral($0.packed))
        }
        let offset = UInt32(objectEntries.count)
        objectEntries += entries
        return objects.add(index) { LiteralObjectDesc(entryOffset: offset, count: $0.count, inlineCap: $0.inlineCap, flags: $0.flags) }
    }

    private mutating func array(_ index: Int) -> Int {
        if let existing = arrays.newIndex(index) { return existing }
        let desc = source.literalArrays[index]
        let range = Int(desc.entryOffset)..<Int(desc.entryOffset) + Int(desc.count)
        let offset: UInt32
        if UInt32(desc.elemKind) == CH_ELEM_PACKED_DOUBLE {
            offset = UInt32(doubles.count)
            doubles += source.literalDoubles[range]
        } else {
            let entries = source.literalArrEntries[range].map { renumberLiteral($0) }
            offset = UInt32(arrayEntries.count)
            arrayEntries += entries
        }
        return arrays.add(index) { LiteralArrayDesc(entryOffset: offset, count: $0.count, elemKind: $0.elemKind, flags: $0.flags) }
    }

    /// The code with the new indexes. `BytecodeModule.functionHashes` must know the same instructions.
    mutating func renumber(_ source: [UInt32]) throws -> [UInt32] {
        var code = source
        var pc = 0
        while pc < code.count {
            let w = code[pc]
            let bx = Int(w >> 16)
            switch w & 0xff {
            case UInt32(CH_OP_LOAD_STR.rawValue):
                code[pc] = w & 0xffff | UInt32(strings.add(bx)) << 16
            case UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_SET_PROP.rawValue),
                 UInt32(CH_OP_CALL_METHOD.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue):
                let ext = code[pc + 1]
                code[pc + 1] = ext & 0xffff_0000 | UInt32(atoms.add(Int(ext & 0xffff)))
            case UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                code[pc] = w & 0xffff | UInt32(object(bx)) << 16
            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                code[pc] = w & 0xffff | UInt32(array(bx)) << 16
            case UInt32(CH_OP_SWITCH_STR.rawValue):
                for entry in stride(from: pc + 2, to: pc + 2 + (2 << bx), by: 2) where code[entry] != .max {
                    code[entry] = UInt32(strings.add(Int(code[entry])))
                }
            default:
                break
            }
            pc += Int(ch_insn_word_count(w))
        }
        return code
    }
}
