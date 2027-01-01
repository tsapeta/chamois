import CChamoisABI
import ChamoisCore

/// The AOT modules that are linked into the program. `register` is the only reference to the code that attaches them, so
/// the linker removes this code, and the C functions for AOT code, from an app that has no AOT module.
// @ref LLP 0004#static-aot-and-pgo -- why `loadModule` must not call `attachStaticAOTIfAvailable` directly
enum StaticAOT {
    private static let lock = ChamoisLock(initialState: ())
    /// Set before the first module is in the registry, and never changed after that: a thread that sees a module in the
    /// registry sees this function too.
    nonisolated(unsafe) private(set) static var attach: ((JSVM, LoadedModule) throws -> Void)?

    static func register(_ module: UnsafePointer<ChAotModule>) {
        lock.withLock { _ in
            if attach == nil { attach = { vm, loaded in try vm.attachStaticAOTIfAvailable(for: loaded) } }
        }
        chamois_static_aot_registry_add(module)
    }
}

/// The initializers of static AOT libraries call this function before `main`.
@_cdecl("chamois_register_static_aot_module")
public func chamoisRegisterStaticAOTModule(_ module: UnsafePointer<ChAotModule>?) {
    if let module { StaticAOT.register(module) }
}

// Native code that attaches to single functions of a file-mapped module, also when an update changed other
// functions. The AOT library contains the compiled functions as a small `.chbc` image with tables of its own.
// A function that gets native code keeps its name, positions, and source text in the module that runs
// (`funcOrigins`), and its code and tables come from the image of the library (`linkedModules`).
// @ref LLP 0004#linked-aot -- which module a function entry takes its code, tables, and identity from
extension JSVM {
    /// The module that has the code and the tables of the function entry `denseId`: the image of an AOT
    /// library for a function that has native code of a linked AOT module, or else the module of the function.
    @inline(__always)
    func resolveFunctionCode(_ denseId: UInt32) -> (mod: LoadedModule, localId: Int)? {
        for mod in linkedModules where denseId &- mod.baseFnId < UInt32(mod.functionCount) {
            return (mod, Int(denseId - mod.baseFnId))
        }
        return resolveFunctionOrigin(denseId)
    }

    /// Gives AOT and JIT code its table of C functions. The interpreter does not need it.
    func installAOTHelpers() {
        if statePtr.pointee.aotHelpers == nil { chamois_init_aot_helpers(statePtr) }
    }

    /// Attaches the native code of a linked AOT module to the functions of `loaded` that have the same code.
    func attachLinkedAOTLocked(_ aotMod: UnsafePointer<ChAotModule>, _ link: ChAotLinkInfo, to loaded: LoadedModule) throws {
        guard case .mapped(let image) = loaded.backing else {
            throw VMError.aotMismatch("The AOT module attaches only to a .chbc file, not to an in-memory module")
        }
        let count = Int(aotMod.pointee.numFunctions)
        guard count > 0, let functions = aotMod.pointee.functions, let words = link.image else { return }
        let aotImage = try words.withMemoryRebound(to: UInt8.self, capacity: Int(link.imageSize)) {
            try MappedBytecodeImage(pinnedBase: $0, count: Int(link.imageSize), verifyChecksum: false)
        }
        guard aotImage.functionCount == count else {
            throw VMError.aotMismatch("Function count mismatch")
        }
        installAOTHelpers()
        let isSameModule = loaded.contentHash == aotMod.pointee.moduleHash && loaded.functionCount == Int(link.sourceFunctionCount)
        let targets = isSameModule
            ? (0..<count).map { Int(link.sourceFunctions[$0]) }
            : functionsWithEqualHash(aotImage, ranks: link.hashRanks, in: image)

        // The entries of the compiled functions have adjacent ids in the order of the library, because native
        // code compares ids: `the id of this function + a constant` is the id of another compiled function.
        let base = funcCount
        ensureFuncMetaCapacity(base + count)
        let regFunctions = aotMod.pointee.regFunctions
        if regFunctions != nil { ensureFuncAotRegFnsCapacity(funcMetaCap) }

        var matches: [(entry: Int, target: Int)] = []
        matches.reserveCapacity(count)
        var icCount = 0
        for (entry, target) in targets.enumerated() where target >= 0 && target < image.functionCount {
            // A function that ran already keeps its entry: closures and frames have its id.
            guard mappedFuncSlotsPtr![mappedSlot(loaded, target)] == 0 else { continue }
            let desc = aotImage.funcDesc(at: entry)
            guard desc.hasSameFrame(as: image.funcDesc(at: target)) else { continue }
            matches.append((entry, target))
            icCount += Int(desc.numICs)
        }
        guard !matches.isEmpty else { return }

        let (strPoolBuf, strPoolCount, atomMapBuf) = try allocModuleTables(
            stringCount: aotImage.stringCount,
            atomCount: aotImage.atomCount,
            doneLocalAtom: aotImage.doneLocalAtom,
            valueLocalAtom: aotImage.valueLocalAtom
        )
        let linked = LoadedModule(
            backing: .mapped(aotImage),
            baseFnId: UInt32(base),
            sourceURL: loaded.sourceURL,
            contentHash: aotImage.contentHash,
            entryFunctionId: aotImage.entryFunctionId,
            functionCount: count,
            stringCount: aotImage.stringCount,
            atomCount: aotImage.atomCount,
            doneLocalAtom: aotImage.doneLocalAtom,
            valueLocalAtom: aotImage.valueLocalAtom,
            realmId: loaded.realmId,
            constBuf: nil,
            strPoolBuf: strPoolBuf,
            strPoolCount: strPoolCount,
            atomMapBuf: atomMapBuf,
            litBufPtr: try LoadedModule.makeLitBufTable(from: aotImage),
            icSlabTargetEntries: icCount
        )
        linked.moduleIndex = loaded.moduleIndex

        // An entry without a function has the id of no closure. A rollback can leave old data in its place.
        funcMetaPtr.advanced(by: base).update(repeating: ChFuncMeta(), count: count)
        funcOriginsPtr.advanced(by: base).update(repeating: ChFuncOrigin(modIndex: loaded.moduleIndex, localId: 0), count: count)
        if regFunctions != nil { funcAotRegFnsPtr!.advanced(by: base).update(repeating: nil, count: count) }
        for (entry, target) in matches {
            let id = base + entry
            var meta = makeFuncMeta(aotImage.funcDesc(at: entry), image: aotImage, module: linked)
            // Closures that this function makes are functions of the module that runs.
            meta.closureBase = loaded.baseFnId + image.funcDesc(at: target).closureBase
            if meta.numIcs > 0 { meta.ics = try linked.allocICs(Int(meta.numIcs)) }
            meta.aotFn = functions[entry]
            funcMetaPtr[id] = meta
            funcOriginsPtr[id] = ChFuncOrigin(modIndex: loaded.moduleIndex, localId: UInt32(target))
            if let regFunctions { funcAotRegFnsPtr![id] = regFunctions[entry] }
            mappedFuncSlotsPtr![mappedSlot(loaded, target)] = UInt32(id) + 1
        }
        funcCount = base + count
        linkedModules.append(linked)
    }

    /// Attaches the linked AOT module of the process-wide registry that has the most functions of `loaded`.
    func attachStaticAOTByHashLocked(to loaded: LoadedModule) throws -> Bool {
        guard case .mapped(let image) = loaded.backing, image.functionHashesPtr != nil else { return false }
        var modules = [UnsafePointer<ChAotModule>?](repeating: nil, count: Int(chamois_static_aot_module_count()))
        let count = modules.withUnsafeMutableBufferPointer { chamois_list_static_aot_modules($0.baseAddress, UInt32($0.count)) }
        var best: (module: UnsafePointer<ChAotModule>, link: ChAotLinkInfo, matches: Int)?
        for case let module? in modules.prefix(Int(count)) {
            guard let link = module.pointee.link?.pointee, let words = link.image else { continue }
            let matches = try words.withMemoryRebound(to: UInt8.self, capacity: Int(link.imageSize)) { bytes in
                let aotImage = try MappedBytecodeImage(pinnedBase: bytes, count: Int(link.imageSize), verifyChecksum: false)
                return functionsWithEqualHash(aotImage, ranks: link.hashRanks, in: image).count { $0 >= 0 }
            }
            if matches > (best?.matches ?? 0) { best = (module, link, matches) }
        }
        guard let best else { return false }
        try attachLinkedAOTLocked(best.module, best.link, to: loaded)
        return true
    }

    private func mappedSlot(_ module: LoadedModule, _ localId: Int) -> Int {
        Int(module.baseFnId & ~CH_UNMAT_FN_BIT) + localId
    }

    /// The function of `image` for each function of `aotImage`, or -1.
    ///
    /// Many small functions of a bundle have equal code. Function number `ranks[i]` of those with the hash
    /// of function `i` gets its native code, as in the bundle that was compiled, because a profile selected
    /// only this one.
    private func functionsWithEqualHash(_ aotImage: MappedBytecodeImage, ranks: UnsafePointer<UInt32>, in image: MappedBytecodeImage) -> [Int] {
        let count = aotImage.functionCount
        var targets = [Int](repeating: -1, count: count)
        guard count > 0, let hashes = aotImage.functionHashesPtr, let candidates = image.functionHashesPtr else { return targets }

        // An open hash table with the first function for each hash. `next` links the functions with equal hashes.
        let capacity = 1 << (Int.bitWidth - (count * 2).leadingZeroBitCount)
        let mask = UInt64(capacity - 1)
        var first = [Int32](repeating: -1, count: capacity)
        var next = [Int32](repeating: -1, count: count)
        var seen = [UInt32](repeating: 0, count: count)
        for i in (0..<count).reversed() {
            var slot = Int(hashes[i] & mask)
            while first[slot] >= 0 && hashes[Int(first[slot])] != hashes[i] { slot = (slot + 1) & (capacity - 1) }
            next[i] = first[slot]
            first[slot] = Int32(i)
        }
        for candidate in 0..<image.functionCount {
            let hash = candidates[candidate]
            var slot = Int(hash & mask)
            while first[slot] >= 0 && hashes[Int(first[slot])] != hash { slot = (slot + 1) & (capacity - 1) }
            guard first[slot] >= 0 else { continue }
            let head = Int(first[slot])
            var i = first[slot]
            while i >= 0 && ranks[Int(i)] != seen[head] { i = next[Int(i)] }
            if i >= 0 { targets[Int(i)] = candidate }
            seen[head] += 1
        }
        return targets
    }
}

private extension MappedBytecodeImage.FuncDesc {
    /// True when closures and call frames of the two functions have the same form. Functions with equal
    /// hashes always do, so this finds only damaged files.
    func hasSameFrame(as other: MappedBytecodeImage.FuncDesc) -> Bool {
        numRegs == other.numRegs && numParams == other.numParams && formalLength == other.formalLength &&
            numUpvalues == other.numUpvalues && numICs == other.numICs && codeLen == other.codeLen &&
            generatorKind == other.generatorKind &&
            flags.subtracting(.hasSourceText) == other.flags.subtracting(.hasSourceText)
    }
}

/// The copies of the modules of a VM or of a checkpoint, for the function entries that refer to them.
struct ClonedModules {
    let modules: [LoadedModule]
    let linkedModules: [LoadedModule]
    private let clones: [LoadedModule.CloneResult]
    private let linkedClones: [LoadedModule.CloneResult]

    init(_ modules: [LoadedModule], linkedModules: [LoadedModule]) throws {
        clones = try modules.map { try $0.cloneForSnapshot() }
        linkedClones = try linkedModules.map { try $0.cloneForSnapshot() }
        self.modules = clones.map(\.module)
        self.linkedModules = linkedClones.map(\.module)
    }

    /// The function entry `id` with pointers into the copies.
    func rebase(_ meta: ChFuncMeta, id: Int, origin: ChFuncOrigin) -> ChFuncMeta {
        let clone: LoadedModule.CloneResult
        if let linked = linkedClones.first(where: { UInt32(id) &- $0.module.baseFnId < UInt32($0.module.functionCount) }) {
            // An entry without a function.
            if meta.pad1 == 0 { return meta }
            clone = linked
        } else if Int(origin.modIndex) < clones.count {
            clone = clones[Int(origin.modIndex)]
        } else {
            return meta
        }
        var meta = meta
        meta.code = clone.rebaseCode(meta.code)
        meta.consts = clone.rebaseConsts(meta.consts)
        meta.ics = clone.rebaseICs(meta.ics)
        meta.strPool = UnsafePointer(clone.module.strPoolBuf)
        meta.atomMap = UnsafePointer(clone.module.atomMapBuf)
        meta.litBuf = clone.module.litBufPtr.map { UnsafePointer($0) }
        return meta
    }
}
