import CChamoisABI
import ChamoisCore

public struct AOTEmitOptions: Sendable {
    public var symbolPrefix: String
    /// Optional mask selecting which function IDs compile to C11 (`true`) vs stay interpreted (`false`).
    public var compileMask: [Bool]?
    /// When `true`, defines `CH_AOT_SIZE_MODE` (non-forced-inline PIC helpers + reduced speculative
    /// cloning) so Clang `-Os` produces 3x to 4x smaller binaries.
    public var sizeMode: Bool
    /// When `true`, emits a `__attribute__((constructor))` that auto-registers `<symbolPrefix>_module`
    /// into `chamois_register_static_aot_module` at process startup for zero-dlopen static linking.
    public var autoRegisterStatic: Bool
    /// When `true`, the native code attaches to single functions of a `.chbc` file by their hashes, also
    /// when an update changed other functions (`LinkedModule`). When `false`, it attaches only to the
    /// whole module that was compiled, which can also be an in-memory `BytecodeModule`.
    public var linked: Bool
    /// False leaves out the call trees, for tests that compare the code with and without them.
    var callTrees = true
    /// The runs of call trees leave them at each of their checks, for tests of the exits.
    var testsCallTreeExits = false

    public init(
        symbolPrefix: String = "chamois_aot",
        compileMask: [Bool]? = nil,
        sizeMode: Bool = false,
        autoRegisterStatic: Bool = false,
        linked: Bool = false
    ) {
        self.symbolPrefix = symbolPrefix
        self.compileMask = compileMask
        self.sizeMode = sizeMode
        self.autoRegisterStatic = autoRegisterStatic
        self.linked = linked
    }

    /// Sanitize an arbitrary stem or module name into a valid C identifier prefix.
    public static func sanitizeSymbolPrefix(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 8)
        for ch in raw {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_") {
                out.append(ch)
            } else {
                out.append("_")
            }
        }
        while out.hasPrefix("__") { out.removeFirst() }
        if out.isEmpty { return "chamois_aot" }
        if let first = out.first, first.isNumber {
            out = "ch_" + out
        }
        return out
    }
}

/// Ahead-of-Time `.chbc` bytecode -> strict-aliasing-clean GNU C11 emitter.
/// Shares `DispatchABI.h` verbatim with the Swift runtime and C computed-goto interpreter.
public enum AOTEmitter {
    public static func emitCModule(
        _ module: BytecodeModule,
        options: AOTEmitOptions = AOTEmitOptions()
    ) throws -> String {
        try emitCModuleInParts(module, options: options).source
    }

    /// The C code of a module. The C compiler can compile it as one file, or as `partCount` parts at the same time
    /// (`-DCH_AOT_PART=0` and so on).
    struct EmittedModule {
        let source: String
        let partCount: Int
    }

    /// The size of the C code of one part in bytes.
    static let defaultPartSize = 1_500_000

    static func emitCModuleInParts(
        _ module: BytecodeModule,
        options: AOTEmitOptions = AOTEmitOptions(),
        partSize: Int = defaultPartSize
    ) throws -> EmittedModule {
        for id in 0..<module.functions.count {
            try module.verifyFunction(id: id)
        }
        let nf = module.functions.count
        var compiled = Array(repeating: true, count: nf)
        if let mask = options.compileMask {
            for i in 0..<nf {
                compiled[i] = i < mask.count ? mask[i] : false
            }
        } else if nf > 32 {
            // Skip giant functions (such as huge top-level bundle initializers or giant
            // unrolled data builders) so they execute in the C interpreter without
            // bloating the generated C11 translation unit or stalling Clang compile times.
            for i in 0..<nf {
                let fn = module.functions[i]
                if fn.code.count > 3000 || (fn.code.count > 800 && !Self.functionHasBackwardJump(fn)) {
                    compiled[i] = false
                }
            }
        }
        guard options.linked else {
            return emitCModule(module, compiled: compiled, link: nil, contentHash: module.contentHash, options: options, partSize: partSize)
        }
        let link = try LinkedModule(module, compiled: compiled)
        return emitCModule(
            link.module,
            compiled: (0..<nf).map { $0 < link.compiledCount },
            link: link,
            contentHash: module.contentHash,
            options: options,
            partSize: partSize
        )
    }

    /// In large modules, the complete inline versions of property reads, writes, and similar operations are only in loops
    /// with at most `shortLoopWords` words, and in functions without loops that have at most `smallFunctionWords` words.
    // @ref LLP 0004#code-size-of-large-modules -- the limits come from measurements
    private static let smallFunctionWords = 60
    private static let shortLoopWords = 200

    private static func emitCModule(
        _ module: BytecodeModule,
        compiled: [Bool],
        link: LinkedModule?,
        contentHash: UInt64,
        options: AOTEmitOptions,
        partSize: Int
    ) -> EmittedModule {
        let prefix = options.symbolPrefix
        let nf = module.functions.count
        let closureTargets = link?.closureTargets ?? ClosureTargets(newIds: nil)
        var out = ""
        out.reserveCapacity(max(nf * 2048, 8192))

        out += "/* Generated by ChamoisAOT (GNU C11) - do not edit */\n"
        out += "/* functions: \(nf), hash: 0x\(String(contentHash, radix: 16)) */\n"
        out += "#define CH_AOT_MODULE 1\n"
        if options.sizeMode {
            out += "#define CH_AOT_SIZE_MODE 1\n"
        }
        if options.testsCallTreeExits { out += "#define CH_TREE_TESTS_EXITS 1\n" }
        out += "#include \"DispatchABI.h\"\n\n"

        // Analyze static callee hints before FastLeaf so Pass-2 nested inline leaves and
        // `this.initialize.apply(this, arguments)` constructor dispatch can resolve targets.
        let calleeHints = analyzeStaticCalleeHints(module: module, compiled: compiled, closureTargets: closureTargets)

        // Analyze inline constructors, forwarding constructor wrappers,
        // speculative inline leaves (Pass 1 + Pass 2 nested), and sunk object-mapper loops
        var inlineLeaves: [InlineLeafSpec] = []
        var inlineLeavesById: [Int: InlineLeafSpec] = [:]
        var baseCtorLeavesById: [Int: InlineCtorLeafSpec] = [:]
        var rawWrappers: [Int: ForwardingCtorWrapperSpec] = [:]
        var sunkObjLoops: [SunkObjLoopSpec] = []
        for id in 0..<nf where compiled[id] {
            if id != Int(module.entryFunctionId) {
                if let ctorInl = FastLeaf.analyzeConstructorLeaf(
                    fn: module.functions[id],
                    fnId: id,
                    atoms: module.atoms
                ) {
                    baseCtorLeavesById[id] = ctorInl
                }
            }
        }
        for id in 0..<nf where compiled[id] && id != Int(module.entryFunctionId) {
            if let wrapSpec = FastLeaf.analyzeForwardingCtorWrapper(
                fn: module.functions[id],
                fnId: id,
                atoms: module.atoms,
                widePropCandidates: calleeHints.widePropCandidates,
                ctorLeavesById: nil
            ) {
                rawWrappers[id] = wrapSpec
            }
        }
        // Pass-2 constructors: allow a single nested nursery-rollback `CONSTRUCT` targeting
        // a Pass-1 direct constructor leaf or a forwarding wrapper (e.g. `this.color = new Color(0, 0, 0)`).
        var ctorLeavesById = baseCtorLeavesById
        for id in 0..<nf where compiled[id] && id != Int(module.entryFunctionId) && ctorLeavesById[id] == nil {
            if let ctorInl = FastLeaf.analyzeConstructorLeaf(
                fn: module.functions[id],
                fnId: id,
                atoms: module.atoms,
                globalCandidates: calleeHints.globalCandidates,
                propCandidates: calleeHints.propCandidates,
                upvalCandidates: calleeHints.upvalCandidates[id] ?? [:],
                baseCtorLeavesById: baseCtorLeavesById,
                forwardingWrappers: rawWrappers
            ) {
                ctorLeavesById[id] = ctorInl
            }
        }
        var forwardingWrappers: [Int: ForwardingCtorWrapperSpec] = [:]
        for wid in rawWrappers.keys.sorted() {
            if let finalized = FastLeaf.analyzeForwardingCtorWrapper(
                fn: module.functions[wid],
                fnId: wid,
                atoms: module.atoms,
                widePropCandidates: calleeHints.widePropCandidates,
                ctorLeavesById: ctorLeavesById
            ) {
                forwardingWrappers[wid] = finalized
            }
        }
        // Drop any Pass-2 constructor referencing a wrapper that ended up with zero eligible initializers.
        ctorLeavesById = ctorLeavesById.filter { _, spec in
            spec.inlineConstructs.values.allSatisfy { csite in
                csite.wrapperIds.allSatisfy { forwardingWrappers[$0] != nil }
            }
        }
        for id in 0..<nf where compiled[id] && id != Int(module.entryFunctionId) {
            if let inl = FastLeaf.analyzeInlineLeaf(
                fn: module.functions[id],
                fnId: id,
                atoms: module.atoms,
                globalCandidates: calleeHints.globalCandidates,
                propCandidates: calleeHints.propCandidates,
                upvalCandidates: calleeHints.upvalCandidates[id] ?? [:],
                ctorLeavesById: ctorLeavesById,
                forwardingWrappers: forwardingWrappers
            ) {
                if !inl.mutatesExisting && !inl.hasColdBailout && inl.inlineConstructs.isEmpty && inl.inlineNativeCalls.isEmpty {
                    inlineLeaves.append(inl)
                }
                inlineLeavesById[id] = inl
            } else if let sl = FastLeaf.analyzeSunkObjLoop(fn: module.functions[id], fnId: id, strings: module.strings) {
                sunkObjLoops.append(sl)
            }
        }
        // Pass-2 & Pass-3 nested inline leaves: small functions calling lower-pass leaves
        // (pure or stageable write-log mutating leaves), with optional Math.* or 1 constructor.
        // Also re-analyze lower-pass leaves that had `hasColdBailout == true` so a real nested
        // leaf replaces a cold-bailout stub (for example `if (t == null) return t; t.markAsNotHeld();`).
        let fnParamCounts = module.functions.map { Int($0.numParams) }
        for pass in 2...2 {
            let prevLeavesById = inlineLeavesById
            for id in 0..<nf where compiled[id] && id != Int(module.entryFunctionId) && (inlineLeavesById[id] == nil || inlineLeavesById[id]!.hasColdBailout) {
                if let nested = FastLeaf.analyzeNestedInlineLeaf(
                    fn: module.functions[id],
                    fnId: id,
                    atoms: module.atoms,
                    fnParamCounts: fnParamCounts,
                    globalCandidates: calleeHints.globalCandidates,
                    propCandidates: calleeHints.propCandidates,
                    upvalCandidates: calleeHints.upvalCandidates[id] ?? [:],
                    baseLeavesById: prevLeavesById,
                    ctorLeavesById: ctorLeavesById,
                    forwardingWrappers: forwardingWrappers,
                    passLevel: pass
                ) {
                    inlineLeavesById[id] = nested
                }
            }
        }
        let activeInlineLeaves = (!options.sizeMode && inlineLeaves.count <= 8) ? inlineLeaves : []
        let activeSunkLoops = (!options.sizeMode && sunkObjLoops.count <= 4) ? sunkObjLoops : []
        let plannedLayouts = options.sizeMode
            ? PlannedModuleLayouts.empty
            : PlannedModuleLayouts.analyzeModule(module, globalCandidates: calleeHints.globalCandidates, upvalCandidates: calleeHints.upvalCandidates)
        let sraModule = options.sizeMode
            ? SraModuleInfo.empty
            : ReturnSraOpt.analyzeModule(
                module: module,
                inlineLeavesById: inlineLeavesById,
                ctorLeavesById: ctorLeavesById,
                forwardingWrappers: forwardingWrappers
            )
        let sunkArgCallees = options.sizeMode
            ? [:]
            : CallSpecOpt.analyzeCallees(module: module, compiled: compiled)
        let unboxedSpecs = UnboxedNumOpt.analyzeModule(
            module,
            compiled: compiled,
            globalCandidates: calleeHints.globalCandidates,
            upvalCandidates: calleeHints.upvalCandidates
        )

        // Forward declarations (mark large functions CH_NOINLINE in multi-function bundles so
        // Clang inlines small constructors/helpers at devirtualized sites without compile bloat)
        let isLargeBundle = nf > 32
        var regEntryKinds = Array(repeating: RegEntryKind.none, count: nf)
        for id in 0..<nf where compiled[id] {
            regEntryKinds[id] = classifyRegEntry(
                module.functions[id],
                fnId: id,
                atoms: module.atoms,
                totalFunctions: nf,
                sizeMode: options.sizeMode,
                propCandidates: calleeHints.propCandidates,
                inlineLeavesById: inlineLeavesById
            )
        }
        let regEntryMask = regEntryKinds.map { $0 == .lazyLeaf }
        let reg6EntryMask = regEntryKinds.map { $0 == .lazyLeaf6 }
        let liveMaskSafe: [Bool] = (0..<nf).map { id in
            guard compiled[id] else { return false }
            let fn = module.functions[id]
            let nregs = Int(fn.numRegs)
            let codeLimit = nf <= 64 ? 600 : 550
            let hasSeededNum = !fn.isTopLevel && fn.generatorKind == 0 && !fn.hasNonSimpleParams &&
                fn.paramTypeHints.prefix(Int(fn.numParams)).contains(.number)
            return nregs <= 31 && fn.code.count <= codeLimit && !hasSeededNum &&
                !functionUsesArgumentsOrTry(fn)
        }
        for id in 0..<nf where compiled[id] {
            let noinl = ((isLargeBundle && module.functions[id].code.count > 100) || ((regEntryMask[id] || reg6EntryMask[id]) && functionHasBackwardJump(module.functions[id]))) ? "CH_NOINLINE " : ""
            if regEntryMask[id] {
                out += "CH_AOT_FN \(noinl)ChAotRegRet \(prefix)_reg_\(id)(ChVmState * __restrict vm, uint64_t * __restrict fregs, uint64_t _clAndFn, uint64_t _curThisVal, uint64_t _a0, uint64_t _a1, uint64_t _a2, uint64_t _a3);\n"
                out += "CH_AOT_FN CH_NOINLINE CH_COLD int32_t \(prefix)_fn_\(id)(ChVmState * __restrict vm, ChCallFrame * __restrict fp, uint64_t * __restrict outRet);\n"
            } else if reg6EntryMask[id] {
                out += "CH_AOT_FN \(noinl)ChAotRegRet \(prefix)_reg6_\(id)(ChVmState * __restrict vm, uint64_t * __restrict fregs, uint64_t _clAndFn, uint64_t _curThisVal, uint64_t _a0, uint64_t _a1, uint64_t _a2, uint64_t _a3, uint64_t _a4, uint64_t _a5);\n"
                out += "CH_AOT_FN CH_NOINLINE CH_COLD int32_t \(prefix)_fn_\(id)(ChVmState * __restrict vm, ChCallFrame * __restrict fp, uint64_t * __restrict outRet);\n"
            } else {
                out += "CH_AOT_FN \(noinl)int32_t \(prefix)_fn_\(id)(ChVmState *vm, ChCallFrame *fp, uint64_t *outRet);\n"
            }
        }
        for id in unboxedSpecs.keys.sorted() {
            UnboxedNumOpt.emitForwardDecl(unboxedSpecs[id]!, prefix: prefix, into: &out)
        }
        if !activeSunkLoops.isEmpty {
            FastLeaf.emitSunkObjLoopPlanTypes(prefix: prefix, into: &out)
        }
        for sl in activeSunkLoops {
            FastLeaf.emitSunkObjLoopDecl(sl, prefix: prefix, into: &out)
        }
        out += "\n"

        // Emit each compiled function into a buffer so we know exactly which targeted
        // inline-leaf and inline-constructor helpers are referenced before emitting their definitions.
        var usedInlineLeafIds: Set<Int> = Set(activeInlineLeaves.map { $0.fnId })
        var usedCtorLeafIds: Set<Int> = []
        var usedInitLeafIds: Set<Int> = []
        var usedForwardingWrapperIds: Set<Int> = []
        var usedSunkArgCalleeIds: Set<Int> = []
        var usedSraLeafIds: Set<Int> = []
        var usedSraLayoutIds: Set<Int> = []
        func emit(_ id: Int, trees: [CallTreeBuilder.Tree], loops: inout CallTreeBuilder.OtherLoops, into text: inout String) -> Set<Int>? {
            emitFunction(
                module.functions[id],
                fnId: id,
                trees: trees,
                module: module,
                closureTargets: closureTargets,
                prefix: prefix,
                isLargeBundle: isLargeBundle,
                compiled: compiled,
                regEntryKind: regEntryKinds[id],
                regEntryMask: regEntryMask,
                reg6EntryMask: reg6EntryMask,
                liveMaskSafe: liveMaskSafe,
                unboxedSpecs: unboxedSpecs,
                inlineLeaves: activeInlineLeaves,
                inlineLeavesById: inlineLeavesById,
                ctorLeavesById: ctorLeavesById,
                forwardingWrappers: forwardingWrappers,
                calleeHints: calleeHints,
                plannedLayouts: plannedLayouts,
                sraModule: sraModule,
                sunkArgCallees: sunkArgCallees,
                sunkLoops: activeSunkLoops,
                usedInlineLeafIds: &usedInlineLeafIds,
                usedCtorLeafIds: &usedCtorLeafIds,
                usedInitLeafIds: &usedInitLeafIds,
                usedForwardingWrapperIds: &usedForwardingWrapperIds,
                usedSunkArgCalleeIds: &usedSunkArgCalleeIds,
                usedSraLeafIds: &usedSraLeafIds,
                usedSraLayoutIds: &usedSraLayoutIds,
                otherLoops: &loops,
                into: &text
            )
        }
        // The loops of a function that the other passes have a version of. The code of the function is not used.
        var knownLoops: [Int: CallTreeBuilder.OtherLoops] = [:]
        func otherLoops(of id: Int) -> CallTreeBuilder.OtherLoops {
            if let known = knownLoops[id] { return known }
            let used = (usedInlineLeafIds, usedCtorLeafIds, usedInitLeafIds, usedForwardingWrapperIds, usedSunkArgCalleeIds, usedSraLeafIds, usedSraLayoutIds)
            var text = "", loops = CallTreeBuilder.OtherLoops()
            _ = emit(id, trees: [], loops: &loops, into: &text)
            (usedInlineLeafIds, usedCtorLeafIds, usedInitLeafIds, usedForwardingWrapperIds, usedSunkArgCalleeIds, usedSraLeafIds, usedSraLayoutIds) = used
            knownLoops[id] = loops
            return loops
        }
        let trees = options.sizeMode || !options.callTrees
            ? [:]
            : CallTreeBuilder.trees(of: module, compiled: compiled, closureTargets: closureTargets, prefix: prefix, otherLoops: otherLoops)
        var funcsOut = ""
        funcsOut.reserveCapacity(max(nf * 2048, 8192))
        var partCount = 1, partStart = 0
        for id in 0..<nf where compiled[id] {
            // @ref LLP 0004#parts-of-large-modules -- the functions of a part have adjacent ids
            if funcsOut.utf8.count - partStart >= partSize {
                partStart = funcsOut.utf8.count
                funcsOut += "#endif\n#if CH_AOT_IN_PART(\(partCount))\n\n"
                partCount += 1
            }
            let start = funcsOut.utf8.count
            var ownTrees = trees[id] ?? []
            while true {
                var loops = CallTreeBuilder.OtherLoops()
                let calledTrees = emit(id, trees: ownTrees, loops: &loops, into: &funcsOut)
                if let calledTrees {
                    let code = ownTrees.filter { calledTrees.contains($0.startPc) }.map(\.code).joined()
                    if !code.isEmpty { funcsOut.insert(contentsOf: code, at: funcsOut.utf8.index(funcsOut.startIndex, offsetBy: start)) }
                    break
                }
                // A pass joined instructions around a label that a tree needs: the function has no trees.
                funcsOut.removeSubrange(funcsOut.utf8.index(funcsOut.startIndex, offsetBy: start)...)
                ownTrees = []
            }
        }

        // Pull transitive SRA helper & layout dependencies before constructor/wrapper pulling.
        var pulledSraWork = true
        while pulledSraWork {
            pulledSraWork = false
            for id in Array(usedSraLeafIds) {
                guard let sra = sraModule.leavesById[id] else { continue }
                for cid in sra.nestedThisSraCall.values {
                    if usedSraLeafIds.insert(cid).inserted { pulledSraWork = true }
                }
                if let lay = sra.producedLayout {
                    usedSraLayoutIds.insert(lay.layoutId)
                }
                for csite in sra.base.inlineConstructs.values {
                    for cid in csite.directCtorIds { usedCtorLeafIds.insert(cid) }
                    for wid in csite.wrapperIds { usedForwardingWrapperIds.insert(wid) }
                }
            }
        }
        for layId in usedSraLayoutIds {
            if let lay = sraModule.layoutsById[layId] {
                if let wid = lay.wrapperFnId {
                    usedForwardingWrapperIds.insert(wid)
                } else {
                    usedCtorLeafIds.insert(lay.initFnId)
                }
            }
        }

        // Pull in transitive helper dependencies in topological order:
        // Pass-4 -> Pass-3 -> Pass-2 -> Pass-1 leaves (including staged `_inls_` variants) -> constructors/wrappers -> init leaves.
        var usedStagedLeafIds: Set<Int> = []
        var pulledLeafWork = true
        while pulledLeafWork {
            pulledLeafWork = false
            for id in Array(usedInlineLeafIds.union(usedStagedLeafIds)) {
                guard let inl = inlineLeavesById[id], inl.hasNestedCalls else { continue }
                let parentIsStaged = usedStagedLeafIds.contains(id)
                let parentUsesLog = inl.usesWriteLog || parentIsStaged
                for cands in inl.nestedCallCandidates.values {
                    for cid in cands {
                        guard let callee = inlineLeavesById[cid] else { continue }
                        if parentUsesLog && callee.canStageInWriteLog && (callee.mutatesExisting || parentIsStaged || !inl.writtenAtoms.isDisjoint(with: callee.readAtoms)) {
                            if usedStagedLeafIds.insert(cid).inserted { pulledLeafWork = true }
                        } else {
                            if usedInlineLeafIds.insert(cid).inserted { pulledLeafWork = true }
                        }
                    }
                }
            }
        }
        for id in usedInlineLeafIds.union(usedStagedLeafIds) {
            if let inl = inlineLeavesById[id] {
                for csite in inl.inlineConstructs.values {
                    for cid in csite.directCtorIds { usedCtorLeafIds.insert(cid) }
                    for wid in csite.wrapperIds { usedForwardingWrapperIds.insert(wid) }
                }
            }
        }
        var pulledCtorWork = true
        while pulledCtorWork {
            pulledCtorWork = false
            for wid in Array(usedForwardingWrapperIds) {
                if let wspec = forwardingWrappers[wid] {
                    for cid in wspec.initLeafIds {
                        if usedInitLeafIds.insert(cid).inserted { pulledCtorWork = true }
                    }
                }
            }
            for cid in usedCtorLeafIds.union(usedInitLeafIds) {
                if let cspec = ctorLeavesById[cid] {
                    for csite in cspec.inlineConstructs.values {
                        for ncid in csite.directCtorIds {
                            if usedCtorLeafIds.insert(ncid).inserted { pulledCtorWork = true }
                        }
                        for nwid in csite.wrapperIds {
                            if usedForwardingWrapperIds.insert(nwid).inserted { pulledCtorWork = true }
                        }
                    }
                }
            }
        }

        // Emit fast-leaf C helpers, TypeScript unboxed numeric helpers, wrapper forward decls,
        // constructors (Pass 1 before Pass 2), init leaves, forwarding wrappers, referenced inline
        // leaf helpers (Pass 1 before Pass 2), and sunk object-mapper helpers
        for id in unboxedSpecs.keys.sorted() {
            let int64Leaf = FastLeaf.analyzeInt64Leaf(unboxedSpecs[id]!)
            if let int64Leaf { FastLeaf.emitInt64Helper(int64Leaf, prefix: prefix, into: &out) }
            UnboxedNumOpt.emitHelper(unboxedSpecs[id]!, allSpecs: unboxedSpecs, int64Leaf: int64Leaf, prefix: prefix, into: &out)
        }
        for wid in usedForwardingWrapperIds.sorted() {
            if let wspec = forwardingWrappers[wid] {
                FastLeaf.emitForwardingWrapperDecl(wspec, prefix: prefix, into: &out)
            }
        }
        for id in usedCtorLeafIds.sorted() {
            if let ctorInl = ctorLeavesById[id], !ctorInl.hasNestedJsCtor {
                FastLeaf.emitConstructorLeafHelper(ctorInl, ctorLeavesById: ctorLeavesById, strings: module.strings, prefix: prefix, into: &out)
            }
        }
        for id in usedCtorLeafIds.sorted() {
            if let ctorInl = ctorLeavesById[id], ctorInl.hasNestedJsCtor {
                FastLeaf.emitConstructorLeafHelper(ctorInl, ctorLeavesById: ctorLeavesById, strings: module.strings, prefix: prefix, into: &out)
            }
        }
        for id in usedInitLeafIds.sorted() {
            if let ctorInl = ctorLeavesById[id] {
                FastLeaf.emitInitLeafHelper(ctorInl, ctorLeavesById: ctorLeavesById, strings: module.strings, prefix: prefix, into: &out)
            }
        }
        for wid in usedForwardingWrapperIds.sorted() {
            if let wspec = forwardingWrappers[wid] {
                FastLeaf.emitForwardingWrapperHelper(wspec, ctorLeavesById: ctorLeavesById, prefix: prefix, into: &out)
            }
        }
        if !usedSraLayoutIds.isEmpty {
            let activeSraLayouts = usedSraLayoutIds.sorted().compactMap { sraModule.layoutsById[$0] }
            ReturnSraOpt.emitMaterializeHelper(layouts: activeSraLayouts, ctorLeavesById: ctorLeavesById, prefix: prefix, into: &out)
        }
        for pass in 1...2 {
            for id in usedSraLeafIds.sorted() {
                if let sra = sraModule.leavesById[id] {
                    let isNested = !sra.nestedThisSraCall.isEmpty
                    if (pass == 1 && !isNested) || (pass == 2 && isNested) {
                        ReturnSraOpt.emitSraLeafHelper(sra, sraModule: sraModule, ctorLeavesById: ctorLeavesById, forwardingWrappers: forwardingWrappers, strings: module.strings, prefix: prefix, into: &out)
                    }
                }
            }
        }
        let activeInlineIds = Set(activeInlineLeaves.map { $0.fnId })
        for pass in 1...2 {
            for id in usedStagedLeafIds.sorted() {
                if let inl = inlineLeavesById[id], inl.passLevel == pass {
                    FastLeaf.emitInlineLeafHelper(inl, baseLeavesById: inlineLeavesById, ctorLeavesById: ctorLeavesById, plannedLayouts: plannedLayouts, strings: module.strings, prefix: prefix, stagedExternalLog: true, into: &out)
                }
            }
            for id in usedInlineLeafIds.sorted() {
                if let inl = inlineLeavesById[id], inl.passLevel == pass {
                    FastLeaf.emitInlineLeafHelper(inl, baseLeavesById: inlineLeavesById, ctorLeavesById: ctorLeavesById, plannedLayouts: plannedLayouts, strings: module.strings, prefix: prefix, into: &out)
                    if pass == 1 && activeInlineIds.contains(id) {
                        FastLeaf.emitSunkInlineLeafHelper(inl, strings: module.strings, prefix: prefix, into: &out)
                    }
                }
            }
        }
        for id in usedSunkArgCalleeIds.sorted() {
            if let spec = sunkArgCallees[id] {
                CallSpecOpt.emitCalleeHelper(spec, prefix: prefix, into: &out)
            }
        }
        for sl in activeSunkLoops {
            FastLeaf.emitSunkObjLoopHelper(sl, sunkLeaves: activeInlineLeaves, allSunkLoops: activeSunkLoops, prefix: prefix, into: &out)
        }
        if partCount == 1 {
            out += funcsOut
        } else {
            out += "/* The functions of \(partCount) parts. -DCH_AOT_PART=<0 to \(partCount - 1)> compiles only one of them. */\n"
            out += "#if CH_AOT_IN_PART(0)\n\n"
            out += funcsOut
            out += "#endif\n#if CH_AOT_IN_PART(0)\n\n"
        }

        // Emit dispatch tables and exported ChAotModule descriptor
        let tableCount = link?.compiledCount ?? nf
        out += "static const ChAotFn \(prefix)_fns[\(max(tableCount, 1))] = {\n"
        if tableCount == 0 {
            out += "    NULL\n"
        } else {
            for id in 0..<tableCount {
                if compiled[id] {
                    out += "    \(prefix)_fn_\(id),\n"
                } else {
                    out += "    NULL,\n"
                }
            }
        }
        out += "};\n\n"

        out += "static const ChAotRegFn \(prefix)_reg_fns[\(max(tableCount, 1))] = {\n"
        if tableCount == 0 {
            out += "    NULL\n"
        } else {
            for id in 0..<tableCount {
                if compiled[id] && regEntryMask[id] {
                    out += "    \(prefix)_reg_\(id),\n"
                } else {
                    out += "    NULL,\n"
                }
            }
        }
        out += "};\n\n"

        link?.emitLinkInfo(prefix: prefix, into: &out)
        out += "CH_AOT_EXPORT const ChAotModule \(prefix)_module = {\n"
        out += "    CH_AOT_ABI_VERSION,\n"
        out += "    \(tableCount)u,\n"
        out += "    UINT64_C(0x\(String(contentHash, radix: 16))),\n"
        out += "    \(prefix)_fns,\n"
        out += "    \(prefix)_reg_fns,\n"
        out += "    \(link == nil ? "NULL" : "&\(prefix)_link")\n"
        out += "};\n"
        if options.autoRegisterStatic {
            out += "\n#if defined(__GNUC__) || defined(__clang__)\n"
            out += "__attribute__((constructor))\n"
            out += "static void \(prefix)_auto_register(void) {\n"
            out += "    chamois_register_static_aot_module(&\(prefix)_module);\n"
            out += "}\n"
            out += "#endif\n"
        }
        if partCount > 1 { out += "#endif\n" }
        return EmittedModule(source: out, partCount: partCount)
    }

    private enum RegEntryKind {
        case none
        /// Call-free small function (0..4 params): lazily materializes ChCallFrame only on cold slow paths.
        case lazyLeaf
        /// Call-free small function (5..6 params): intra-module direct 6-arg lazy-frame entry.
        case lazyLeaf6
    }

    private static let regLeafExcludedMethodNames: Set<String> = [
        "push", "pop", "indexOf", "includes", "test", "exec", "replace",
        "charCodeAt", "get", "set", "has", "add", "apply", "call",
    ]

    private static func classifyRegEntry(
        _ fn: FunctionBytecode,
        fnId: Int,
        atoms: [String],
        totalFunctions: Int,
        sizeMode: Bool,
        propCandidates: [String: [Int]],
        inlineLeavesById: [Int: InlineLeafSpec]
    ) -> RegEntryKind {
        let nregs = Int(fn.numRegs)
        guard nregs <= 24, Int(fn.numParams) <= 6, !fn.isTopLevel, fn.generatorKind == 0 else {
            return .none
        }
        let maxWords = 120
        var switchPayload = 0
        var hasInlinedMethodCall = false
        for ins in decodeInstructions(fn.code) {
            let c = ins.c
            switch ins.op {
            case UInt32(CH_OP_ENTER_TRY.rawValue),
                 UInt32(CH_OP_LEAVE_TRY.rawValue),
                 UInt32(CH_OP_LOAD_ARGUMENTS.rawValue),
                 UInt32(CH_OP_SUPER_INIT.rawValue),
                 UInt32(CH_OP_CALL.rawValue),
                 UInt32(CH_OP_CALL_THIS.rawValue),
                 UInt32(CH_OP_CONSTRUCT.rawValue),
                 UInt32(CH_OP_THROW.rawValue):
                return .none
            case UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                if ins.op == UInt32(CH_OP_TAIL_CALL.rawValue) && ins.methodPc == nil { return .none }
                // Allow 0..4 param lazyLeaf functions whose only calls are method calls
                // covered by FastLeaf helpers (zero frame push on the hot path; cold fallbacks
                // materialize fp lazily via CH_ENSURE_FRAME()).
                guard !sizeMode, Int(fn.numParams) <= 4, c <= 4 else {
                    return .none
                }
                let atomIdx = Int(ins.extAtom)
                guard atomIdx < atoms.count else { return .none }
                let mName = atoms[atomIdx]
                let excluded = regLeafExcludedMethodNames.contains(mName) && !(mName == "add" && (propCandidates[mName]?.contains(where: { cid in cid != fnId && inlineLeavesById[cid] != nil }) ?? false))
                guard !excluded,
                      let cands = propCandidates[mName], !cands.isEmpty else {
                    return .none
                }
                let hasLeaf = cands.contains { cid in
                    cid != fnId && (inlineLeavesById[cid].map { c <= $0.numParams && $0.insts.count <= 64 && !$0.hasColdBailout } ?? false)
                }
                let allowDirectRegMethod = hasLeaf || (nregs <= 16 && cands.contains { $0 != fnId })
                guard allowDirectRegMethod else { return .none }
                hasInlinedMethodCall = true
            case UInt32(CH_OP_LOAD_THIS.rawValue):
                if ins.b == 3 { return .none } // new.target reads fp->newTarget
            case UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
                switchPayload += max(0, ins.len - 2)
            default:
                break
            }
        }
        guard (fn.code.count - switchPayload) <= maxWords else { return .none }
        if hasInlinedMethodCall { return .lazyLeaf }
        return Int(fn.numParams) <= 4 ? .lazyLeaf : .lazyLeaf6
    }

    private static func functionUsesArgumentsOrTry(_ fn: FunctionBytecode) -> Bool {
        var pc = 0
        while pc < fn.code.count {
            let w = fn.code[pc]
            let op = w & 0xff
            if op == UInt32(CH_OP_LOAD_ARGUMENTS.rawValue) ||
               op == UInt32(CH_OP_SUPER_INIT.rawValue) ||
               op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                return true
            }
            pc += Int(ch_insn_word_count(w))
        }
        return false
    }

    private static func functionUsesArguments(_ fn: FunctionBytecode) -> Bool {
        var pc = 0
        while pc < fn.code.count {
            let w = fn.code[pc]
            let op = w & 0xff
            if op == UInt32(CH_OP_LOAD_ARGUMENTS.rawValue) || op == UInt32(CH_OP_SUPER_INIT.rawValue) {
                return true
            }
            pc += Int(ch_insn_word_count(w))
        }
        return false
    }

    private static func functionHasBackwardJump(_ fn: FunctionBytecode) -> Bool {
        var pc = 0
        while pc < fn.code.count {
            let w = fn.code[pc]
            let op = w & 0xff
            if op == UInt32(CH_OP_JMP.rawValue) ||
               op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
                if sbx < 0 { return true }
            }
            pc += Int(ch_insn_word_count(w))
        }
        return false
    }

    // @ref LLP 0004#static-callee-hints -- only a guess: each use must compare the function id at run time
    private struct StaticCalleeHints {
        let globalCandidates: [String: [Int]]
        let propCandidates: [String: [Int]]
        /// Wider property-method table (up to 16 candidates per property name) for `switch`-dispatched
        /// `this.initialize.apply(this, arguments)` inline constructor initialization.
        let widePropCandidates: [String: [Int]]
        /// The getters of classes and of `Object.defineProperty(object, "name", { get })`, by property name.
        let getterCandidates: [String: [Int]]
        /// Maps `enclosingFnId -> upvalIdx -> [candidateCalleeFnId]` for IIFE / closure-captured functions and classes.
        let upvalCandidates: [Int: [Int: [Int]]]
        /// The functions that a `LOAD_CELL` of a cell of the same function can read: function id, then pc.
        let cellReadCandidates: [Int: [Int: [Int]]]
        let privateNames: PrivateNameSites
    }

    /// The places where a function uses the key of a private name (`#x`), found in the code that makes the keys.
    // @ref LLP 0003#private-names -- a hint only: the code checks the key
    struct PrivateNameSites {
        /// The pc of each GET_ELEM and SET_ELEM with such a key, by function.
        var elements: [Int: Set<Int>] = [:]
        /// The captured variables with a key, by function.
        var upvalues: [Int: Set<Int>] = [:]
        /// The captured variables with the array of all keys of a class.
        var listUpvalues: [Int: Set<Int>] = [:]
    }

    /// The first element of a property path that starts at a captured variable: this bit and the index of the variable.
    private static let capturedVariableRoot: UInt32 = 0x8000_0000

    private static func analyzeStaticCalleeHints(module: BytecodeModule, compiled: [Bool], closureTargets: ClosureTargets) -> StaticCalleeHints {
        var globalMap: [String: [Int]] = [:]
        var propMap: [String: [Int]] = [:]
        var getterMap: [String: [Int]] = [:]
        var upvalMap: [Int: [Int: [Int]]] = [:]
        let nf = module.functions.count

        func record(_ map: inout [String: [Int]], name: String, fnId: Int, limit: Int) {
            guard !name.isEmpty else { return }
            if var list = map[name] {
                if list.count <= limit && !list.contains(fnId) {
                    list.append(fnId)
                    map[name] = list
                }
            } else {
                map[name] = [fnId]
            }
        }

        func recordUpval(_ childFn: Int, _ uvIdx: Int, _ targetFn: Int) {
            var byUv = upvalMap[childFn] ?? [:]
            var list = byUv[uvIdx] ?? []
            if list.count <= 4 && !list.contains(targetFn) {
                list.append(targetFn)
                byUv[uvIdx] = list
                upvalMap[childFn] = byUv
            }
        }

        // Pre-scan small closure-factory functions (such as `Class.create = function() { return function() { ... }; }`)
        // whose only return paths return a freshly created `NEW_CLOSURE`, so callers propagate the returned closure hint.
        var factoryReturnFnId: [Int: Int] = [:]
        for id in 0..<nf where compiled[id] {
            let fn = module.functions[id]
            let insts = decodeInstructions(fn.code)
            guard !insts.isEmpty && insts.count <= 16 else { continue }
            var hasBackJump = false
            var jTargets: Set<Int> = []
            for ins in insts {
                if ins.op == UInt32(CH_OP_JMP.rawValue) || ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) || ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                    if ins.sbx < 0 { hasBackJump = true; break }
                    jTargets.insert(ins.pc + ins.len + ins.sbx)
                }
            }
            if hasBackJump { continue }
            var regNewCl: [Int: Int] = [:]
            var retTarget: Int? = nil
            var ok = true
            var reachable = true
            for ins in insts {
                if jTargets.contains(ins.pc) {
                    reachable = true
                    regNewCl.removeAll()
                }
                if !reachable { continue }
                switch ins.op {
                case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                    let tid = closureTargets.id(fn, ins.bx)
                    if tid < nf && compiled[tid] { regNewCl[ins.a] = tid } else { regNewCl.removeValue(forKey: ins.a) }
                case UInt32(CH_OP_MOVE.rawValue):
                    if let t = regNewCl[ins.b] { regNewCl[ins.a] = t } else { regNewCl.removeValue(forKey: ins.a) }
                case UInt32(CH_OP_RET.rawValue):
                    guard let t = regNewCl[ins.a] else { ok = false; break }
                    if let prev = retTarget, prev != t { ok = false; break }
                    retTarget = t
                    reachable = false
                case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_THROW.rawValue):
                    reachable = false
                case UInt32(CH_OP_NOP.rawValue),
                     UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                     UInt32(CH_OP_SET_CL_UPVAL.rawValue), UInt32(CH_OP_SET_PROP.rawValue):
                    break
                default:
                    regNewCl.removeValue(forKey: ins.a)
                }
                if !ok { break }
            }
            if ok, let t = retTarget {
                factoryReturnFnId[id] = t
            }
        }

        var privateNames = PrivateNameSites()
        var cellReadMap: [Int: [Int: [Int]]] = [:]
        var paramMap: [Int: [Int: [Int]]] = [:]
        func recordParam(_ targetFn: Int, _ paramIdx: Int, _ argFn: Int) {
            var byP = paramMap[targetFn] ?? [:]
            var list = byP[paramIdx] ?? []
            if list.count <= 4 && !list.contains(argFn) {
                list.append(argFn)
                byP[paramIdx] = list
                paramMap[targetFn] = byP
            }
        }

        // Run 3 passes so top-level SET_GLOBAL -> GET_GLOBAL -> paramMap -> SET_PROP chains propagate cleanly.
        for _ in 0..<3 {
            for id in 0..<nf {
                let fn = module.functions[id]
                let insts = decodeInstructions(fn.code)
                var labels: Set<Int> = []
                for ins in insts {
                    if ins.op == UInt32(CH_OP_JMP.rawValue) ||
                       ins.op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
                       ins.op == UInt32(CH_OP_JMP_TRUE.rawValue) ||
                       ins.op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                        labels.insert(ins.pc + 1 + ins.sbx)
                    } else if !ins.switchTargets.isEmpty {
                        for t in ins.switchTargets { labels.insert(t) }
                    }
                }
                var clRegToFnIds: [Int: [Int]] = paramMap[id] ?? [:]
                var cellIdAtReg: [Int: Int] = [:]
                var cellFnIds: [Int: [Int]] = [:]
                // A function with many variables keeps some of their cells in an array (`planSpill` in
                // Compiler.swift): the register of the array, then the cell of each element.
                var cellsOfArray: [Int: [Int]] = [:]
                var regInt: [Int: Int] = [:]
                var upvalCellLinks: [(childFn: Int, uvIdx: Int, cellId: Int)] = []
                var regGlobalName: [Int: String] = [:]
                var regConstStr: [Int: String] = [:]
                // The functions that are the property `get` of the object in a register.
                var regGetProp: [Int: [Int]] = [:]
                var privateKeyRegs: Set<Int> = [], privateListRegs: Set<Int> = []

                // `Object.defineProperty(object, "name", { get: function })`.
                func recordDefinedGetter(_ ins: DecodedInst, firstArg: Int) {
                    guard ins.c == 3, let name = regConstStr[firstArg + 1], let cands = regGetProp[firstArg + 2] else { return }
                    for tid in cands { record(&getterMap, name: name, fnId: tid, limit: 4) }
                }

                for ins in insts {
                    if labels.contains(ins.pc) {
                        privateKeyRegs.removeAll()
                        privateListRegs.removeAll()
                        clRegToFnIds.removeAll()
                        regGlobalName.removeAll()
                        regConstStr.removeAll()
                        regInt.removeAll()
                        regGetProp.removeAll()
                    }
                    if ins.op == UInt32(CH_OP_LOAD_INT.rawValue) { regInt[ins.a] = ins.sbx }
                    if ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue) || ins.op == UInt32(CH_OP_NEW_OBJ_BUF.rawValue) { regGetProp[ins.a] = nil }
                    trackPrivateNames(ins, in: id, calledGlobal: regGlobalName[ins.b], capturingFunction: clRegToFnIds[ins.a],
                                      keys: &privateKeyRegs, lists: &privateListRegs, sites: &privateNames)
                    switch ins.op {
                    case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                        let tid = closureTargets.id(fn, ins.bx)
                        if tid < nf && compiled[tid] {
                            clRegToFnIds[ins.a] = [tid]
                        } else {
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_LOAD_STR.rawValue):
                        if ins.bx < module.strings.count {
                            regConstStr[ins.a] = module.strings[ins.bx]
                        } else {
                            regConstStr.removeValue(forKey: ins.a)
                        }
                        clRegToFnIds.removeValue(forKey: ins.a)
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_GET_UPVAL.rawValue):
                        if let cands = upvalMap[id]?[ins.b] {
                            clRegToFnIds[ins.a] = cands
                        } else {
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_GET_GLOBAL.rawValue):
                        let atomIdx = Int(ins.extAtom)
                        if atomIdx < module.atoms.count {
                            let gName = module.atoms[atomIdx]
                            regGlobalName[ins.a] = gName
                            if let cands = globalMap[gName], cands.count == 1 {
                                clRegToFnIds[ins.a] = cands
                            } else {
                                clRegToFnIds.removeValue(forKey: ins.a)
                            }
                        } else {
                            regGlobalName.removeValue(forKey: ins.a)
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_NEW_ARRAY.rawValue):
                        cellsOfArray[ins.a] = []
                        clRegToFnIds.removeValue(forKey: ins.a)
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_ARRAY_PUSH.rawValue):
                        if cellsOfArray[ins.a] != nil {
                            if let cid = cellIdAtReg[ins.b] { cellsOfArray[ins.a]!.append(cid) } else { cellsOfArray[ins.a] = nil }
                        }
                    case UInt32(CH_OP_GET_ELEM.rawValue):
                        if let cells = cellsOfArray[ins.b], let i = regInt[ins.c], i >= 0 && i < cells.count {
                            cellIdAtReg[ins.a] = cells[i]
                        } else {
                            cellIdAtReg.removeValue(forKey: ins.a)
                        }
                        clRegToFnIds.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_LOAD_CELL.rawValue):
                        if let cid = cellIdAtReg[ins.b], let cands = cellFnIds[cid] {
                            clRegToFnIds[ins.a] = cands
                            cellReadMap[id, default: [:]][ins.pc] = cands
                        } else if let cands = clRegToFnIds[ins.b] {
                            clRegToFnIds[ins.a] = cands
                        } else {
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_NEW_CELL.rawValue):
                        let cid = ins.pc
                        cellIdAtReg[ins.a] = cid
                        if let cands = clRegToFnIds[ins.b] {
                            for t in cands {
                                var list = cellFnIds[cid] ?? []
                                if list.count <= 4 && !list.contains(t) { list.append(t); cellFnIds[cid] = list }
                            }
                        }
                        clRegToFnIds.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_STORE_CELL.rawValue):
                        if let cid = cellIdAtReg[ins.a], let cands = clRegToFnIds[ins.b] {
                            for t in cands {
                                var list = cellFnIds[cid] ?? []
                                if list.count <= 4 && !list.contains(t) { list.append(t); cellFnIds[cid] = list }
                            }
                        }
                    case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
                        if let childCands = clRegToFnIds[ins.a], childCands.count == 1, let childFn = childCands.first {
                            if let valCands = clRegToFnIds[ins.c] {
                                for t in valCands { recordUpval(childFn, ins.b, t) }
                            } else if let cid = cellIdAtReg[ins.c] {
                                upvalCellLinks.append((childFn: childFn, uvIdx: ins.b, cellId: cid))
                            }
                        }
                    case UInt32(CH_OP_MOVE.rawValue):
                        if let cands = clRegToFnIds[ins.b] {
                            clRegToFnIds[ins.a] = cands
                        } else {
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        if let cid = cellIdAtReg[ins.b] {
                            cellIdAtReg[ins.a] = cid
                        } else {
                            cellIdAtReg.removeValue(forKey: ins.a)
                        }
                        if let gn = regGlobalName[ins.b] {
                            regGlobalName[ins.a] = gn
                        } else {
                            regGlobalName.removeValue(forKey: ins.a)
                        }
                        if let cs = regConstStr[ins.b] {
                            regConstStr[ins.a] = cs
                        } else {
                            regConstStr.removeValue(forKey: ins.a)
                        }
                        regGetProp[ins.a] = regGetProp[ins.b]
                    case UInt32(CH_OP_SET_GLOBAL.rawValue):
                        let atomIdx = Int(ins.extAtom)
                        if let cands = clRegToFnIds[ins.a], cands.count == 1, let tid = cands.first, atomIdx < module.atoms.count {
                            record(&globalMap, name: module.atoms[atomIdx], fnId: tid, limit: 4)
                        }
                    case UInt32(CH_OP_SET_PROP.rawValue):
                        let atomIdx = Int(ins.extAtom)
                        if let cands = clRegToFnIds[ins.b], cands.count <= 4, atomIdx < module.atoms.count {
                            for tid in cands {
                                record(&propMap, name: module.atoms[atomIdx], fnId: tid, limit: 16)
                            }
                            if module.atoms[atomIdx] == "get" { regGetProp[ins.a] = cands }
                        }
                    case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                        let argBase = (ins.op == UInt32(CH_OP_CALL.rawValue)) ? (ins.b + 1) : (ins.b + 2)
                        if ins.op == UInt32(CH_OP_CALL.rawValue),
                           let gName = regGlobalName[ins.b],
                           (gName == "__ch_decl_func" || gName == "__ch_decl_lex"),
                           ins.c >= 2,
                           let declName = regConstStr[argBase],
                           let valCands = clRegToFnIds[argBase + 1],
                           valCands.count == 1, let tid = valCands.first {
                            record(&globalMap, name: declName, fnId: tid, limit: 4)
                        }
                        // A method of a class: `__ch_def_method(target, name, closure)`.
                        if ins.op == UInt32(CH_OP_CALL.rawValue), regGlobalName[ins.b] == "__ch_def_method", ins.c == 3,
                           let methodName = regConstStr[argBase + 1], let cands = clRegToFnIds[argBase + 2] {
                            for tid in cands { record(&propMap, name: methodName, fnId: tid, limit: 16) }
                        }
                        // A getter of a class or an object literal: `__ch_def_accessor(target, name, getter, setter)`.
                        if ins.op == UInt32(CH_OP_CALL.rawValue), regGlobalName[ins.b] == "__ch_def_accessor", ins.c >= 4,
                           let name = regConstStr[argBase + 1], let cands = clRegToFnIds[argBase + 2] {
                            for tid in cands { record(&getterMap, name: name, fnId: tid, limit: 4) }
                        }
                        if ins.op == UInt32(CH_OP_CALL_THIS.rawValue) { recordDefinedGetter(ins, firstArg: argBase) }
                        if let cands = clRegToFnIds[ins.b], cands.count == 1, let fid = cands.first {
                            if fid < nf {
                                let maxP = min(ins.c, Int(module.functions[fid].numParams))
                                for k in 0..<maxP {
                                    if let argCands = clRegToFnIds[argBase + k] {
                                        for t in argCands { recordParam(fid, k, t) }
                                    }
                                }
                            }
                            if let retTid = factoryReturnFnId[fid] {
                                clRegToFnIds[ins.a] = [retTid]
                            } else {
                                clRegToFnIds.removeValue(forKey: ins.a)
                            }
                        } else {
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_CALL_METHOD.rawValue):
                        let atomIdx = Int(ins.extAtom)
                        recordDefinedGetter(ins, firstArg: ins.b + 1)
                        if atomIdx < module.atoms.count,
                           let cands = propMap[module.atoms[atomIdx]],
                           cands.count == 1, let fid = cands.first, let retTid = factoryReturnFnId[fid] {
                            clRegToFnIds[ins.a] = [retTid]
                        } else {
                            clRegToFnIds.removeValue(forKey: ins.a)
                        }
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                         UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
                         UInt32(CH_OP_SET_ELEM.rawValue),
                         UInt32(CH_OP_SET_PROTO.rawValue), UInt32(CH_OP_RET.rawValue),
                         UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue),
                         UInt32(CH_OP_SWITCH_STR.rawValue):
                        break
                    default:
                        clRegToFnIds.removeValue(forKey: ins.a)
                        cellIdAtReg.removeValue(forKey: ins.a)
                        regGlobalName.removeValue(forKey: ins.a)
                        regConstStr.removeValue(forKey: ins.a)
                    }
                }
                for link in upvalCellLinks {
                    if let cands = cellFnIds[link.cellId] {
                        for t in cands { recordUpval(link.childFn, link.uvIdx, t) }
                    }
                }
            }
        }

        let filteredGlobals = globalMap.filter { $0.value.count >= 1 && $0.value.count <= 4 }
        let filteredProps = propMap.filter { $0.value.count >= 1 && $0.value.count <= 8 }
        let filteredWideProps = propMap.filter { $0.value.count >= 1 && $0.value.count <= 16 }
        var filteredUpvals: [Int: [Int: [Int]]] = [:]
        for (fid, byUv) in upvalMap {
            let clean = byUv.filter { $0.value.count >= 1 && $0.value.count <= 4 }
            if !clean.isEmpty { filteredUpvals[fid] = clean }
        }
        return StaticCalleeHints(
            globalCandidates: filteredGlobals,
            propCandidates: filteredProps,
            widePropCandidates: filteredWideProps,
            getterCandidates: getterMap.filter { $0.value.count <= 4 },
            upvalCandidates: filteredUpvals,
            cellReadCandidates: cellReadMap.mapValues { $0.filter { $0.value.count <= 4 } },
            privateNames: privateNames
        )
    }

    /// Follows the keys of private names from the calls that make them to the instructions that use them.
    private static func trackPrivateNames(
        _ ins: DecodedInst, in fnId: Int, calledGlobal: String?, capturingFunction: [Int]?,
        keys: inout Set<Int>, lists: inout Set<Int>, sites: inout PrivateNameSites
    ) {
        var isKey = false, isList = false
        switch ins.op {
        case UInt32(CH_OP_CALL.rawValue):
            isKey = calledGlobal == "__ch_priv_name" || calledGlobal == "__ch_priv_brand" || calledGlobal == "__ch_priv_define_key"
            isList = calledGlobal == "__ch_priv_names"
        case UInt32(CH_OP_MOVE.rawValue):
            isKey = keys.contains(ins.b)
            isList = lists.contains(ins.b)
        case UInt32(CH_OP_GET_UPVAL.rawValue):
            isKey = sites.upvalues[fnId]?.contains(ins.b) == true
            isList = sites.listUpvalues[fnId]?.contains(ins.b) == true
        case UInt32(CH_OP_GET_ELEM.rawValue):
            if keys.contains(ins.c) { sites.elements[fnId, default: []].insert(ins.pc) }
            isKey = lists.contains(ins.b)
        case UInt32(CH_OP_SET_ELEM.rawValue):
            if keys.contains(ins.b) { sites.elements[fnId, default: []].insert(ins.pc) }
            return
        case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
            guard let target = capturingFunction, target.count == 1 else { return }
            if keys.contains(ins.c) { sites.upvalues[target[0], default: []].insert(ins.b) }
            if lists.contains(ins.c) { sites.listUpvalues[target[0], default: []].insert(ins.b) }
            return
        case UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_STORE_CELL.rawValue),
             UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_SET_PROTO.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
             UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_RET.rawValue):
            return
        default:
            break
        }
        if isKey { keys.insert(ins.a) } else { keys.remove(ins.a) }
        if isList { lists.insert(ins.a) } else { lists.remove(ins.a) }
    }

    /// Writes the C function of a function, and returns the start of each tree that it calls. The result is nil when the code does not have
    /// the labels that these trees need. `otherLoops` gets the loops that the loop passes have a version of.
    private static func emitFunction(
        _ fn: FunctionBytecode,
        fnId: Int,
        trees: [CallTreeBuilder.Tree],
        module: BytecodeModule,
        closureTargets: ClosureTargets,
        prefix: String,
        isLargeBundle: Bool,
        compiled: [Bool],
        regEntryKind: RegEntryKind,
        regEntryMask: [Bool],
        reg6EntryMask: [Bool],
        liveMaskSafe: [Bool],
        unboxedSpecs: [Int: UnboxedNumSpec],
        inlineLeaves: [InlineLeafSpec],
        inlineLeavesById: [Int: InlineLeafSpec],
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec],
        calleeHints: StaticCalleeHints,
        plannedLayouts: PlannedModuleLayouts,
        sraModule: SraModuleInfo,
        sunkArgCallees: [Int: SunkArgCalleeSpec],
        sunkLoops: [SunkObjLoopSpec],
        usedInlineLeafIds: inout Set<Int>,
        usedCtorLeafIds: inout Set<Int>,
        usedInitLeafIds: inout Set<Int>,
        usedForwardingWrapperIds: inout Set<Int>,
        usedSunkArgCalleeIds: inout Set<Int>,
        usedSraLeafIds: inout Set<Int>,
        usedSraLayoutIds: inout Set<Int>,
        otherLoops: inout CallTreeBuilder.OtherLoops,
        into out: inout String
    ) -> Set<Int>? {
        let nregs = Int(fn.numRegs)
        // Discover jump targets & try catch targets before scalar-register sizing so collapsed
        // string-switch chains don't penalize effective code size.
        var labelPcs: Set<Int> = []
        var backJumpTargetPcs: Set<Int> = []
        var catchPcs: Set<Int> = []
        var scan = 0
        while scan < fn.code.count {
            let w = fn.code[scan]
            let op = w & 0xff
            let sbx = Int(Int16(bitPattern: UInt16(w >> 16)))
            if op == UInt32(CH_OP_JMP.rawValue) ||
               op == UInt32(CH_OP_JMP_FALSE.rawValue) ||
               op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                let target = scan + 1 + sbx
                labelPcs.insert(target)
                if sbx < 0 { backJumpTargetPcs.insert(target) }
            } else if op == UInt32(CH_OP_ENTER_TRY.rawValue) {
                let target = scan + 1 + sbx
                labelPcs.insert(target)
                catchPcs.insert(target)
            } else if op == UInt32(CH_OP_SWITCH_INT.rawValue) {
                let range = Int(w >> 16)
                let total = 3 + range
                if scan + total <= fn.code.count {
                    let basePc = scan + total
                    labelPcs.insert(basePc + Int(Int32(bitPattern: fn.code[scan + 2])))
                    for si in 0..<range {
                        labelPcs.insert(basePc + Int(Int32(bitPattern: fn.code[scan + 3 + si])))
                    }
                }
            } else if op == UInt32(CH_OP_SWITCH_STR.rawValue) {
                let log2Sz = Int(w >> 16)
                if log2Sz <= 12 {
                    let sz = 1 << log2Sz
                    let total = 2 + 2 * sz
                    if scan + total <= fn.code.count {
                        let basePc = scan + total
                        labelPcs.insert(basePc + Int(Int32(bitPattern: fn.code[scan + 1])))
                        for si in 0..<sz {
                            if fn.code[scan + 2 + 2 * si] != 0xFFFF_FFFF {
                                labelPcs.insert(basePc + Int(Int32(bitPattern: fn.code[scan + 3 + 2 * si])))
                            }
                        }
                    }
                }
            }
            scan += Int(ch_insn_word_count(w))
        }
        var writtenLabels: Set<Int> = [], calledTrees: Set<Int> = []
        let decodedInsts = decodeInstructions(fn.code)
        // The reads of methods for tail calls (`joinMethodTailCalls`).
        let methodReadPcs = Set(decodedInsts.lazy.filter { $0.op == UInt32(CH_OP_TAIL_CALL.rawValue) }.compactMap(\.methodPc))
        var pcToInstIdx: [Int: Int] = [:]
        pcToInstIdx.reserveCapacity(decodedInsts.count)
        for (i, ins) in decodedInsts.enumerated() { pcToInstIdx[ins.pc] = i }

        let rawStringSwitchChains = detectStringSwitchChains(
            insts: decodedInsts,
            strings: module.strings,
            labelPcs: labelPcs.union(trees.lazy.flatMap(\.labels)),
            catchPcs: catchPcs
        )
        let stringSwitchSavedWords = rawStringSwitchChains.values.reduce(0) { $0 + ($1.endPc - $1.startPc) }
        var switchTablePayloadWords = 0
        for ins in decodedInsts where ins.op == UInt32(CH_OP_SWITCH_INT.rawValue) || ins.op == UInt32(CH_OP_SWITCH_STR.rawValue) {
            switchTablePayloadWords += max(0, ins.len - 2)
        }
        let effectiveCodeCount = fn.code.count - stringSwitchSavedWords - switchTablePayloadWords

        // With liveness-filtered spills/reloads and compact inline AOT helpers, functions up to
        // 40 registers / 600 bytecode words (40 / 550 in large bundles) keep all registers in
        // scalar C locals; larger non-cold functions promote their top 16 loop-weighted hottest
        // registers to C locals instead of hitting fp->regs[] memory on every instruction.
        let useFullScalarRegs = (module.functions.count <= 64)
            ? (nregs <= 40 && effectiveCodeCount <= 600)
            : (nregs <= 40 && effectiveCodeCount <= 550)
        let hasTAHints = fn.paramTypeHints.contains { $0.typedArrayKind != nil }
        let hasBackJump = Self.functionHasBackwardJump(fn)
        let isColdEntry = (fnId == Int(module.entryFunctionId)) &&
            (!hasBackJump || (module.functions.count > 16 && fn.code.count > 200))
        let useCompactOps = isColdEntry || (!hasBackJump && effectiveCodeCount > 250) || (isLargeBundle && effectiveCodeCount > 1500)
        let canPromoteHotRegs = !useFullScalarRegs && !isColdEntry && !useCompactOps && nregs <= 256 && effectiveCodeCount <= 1200
        let liveness = (useFullScalarRegs || canPromoteHotRegs || (!rawStringSwitchChains.isEmpty && nregs <= 256) || ((hasTAHints || hasBackJump) && nregs <= 256 && fn.code.count <= 8000))
            ? computeLiveness(insts: decodedInsts, nregs: nregs, numParams: Int(fn.numParams), catchPcs: catchPcs)
            : nil
        let scalarRegs: RegSet
        if useFullScalarRegs {
            scalarRegs = RegSet.all(count: nregs)
        } else if canPromoteHotRegs, let lv = liveness {
            scalarRegs = Self.selectHotScalarRegs(insts: decodedInsts, liveness: lv, nregs: nregs, maxCount: 16)
        } else {
            scalarRegs = RegSet()
        }
        var needsTdzThrowLabel = false
        let effectiveRegKind: RegEntryKind = useFullScalarRegs ? regEntryKind : .none
        let isRegEntry = effectiveRegKind != .none
        let isReg6Entry = effectiveRegKind == .lazyLeaf6
        let isLazyReg = effectiveRegKind != .none
        let noinl = ((isLargeBundle && fn.code.count > 100) || (isRegEntry && hasBackJump)) ? "CH_NOINLINE " : ""
        let paramCount = Int(fn.numParams)
        let regTag = isReg6Entry ? ", reg6-leaf" : (isRegEntry ? ", reg-leaf" : "")
        out += "/* JS function '\(fn.name)' (id=\(fnId), regs=\(nregs), params=\(fn.numParams)\(regTag)) */\n"
        let useLiveMask = (fnId < liveMaskSafe.count && liveMaskSafe[fnId]) && useFullScalarRegs
        let setLiveMaskMacro = useLiveMask
            ? "#define CH_SET_LIVE_MASK(m_) do { fp->pad = CH_FRAME_LIVE_MASK_FLAG | (m_); } while (0)\n"
            : "#define CH_SET_LIVE_MASK(m_) ((void)0)\n"
        if isRegEntry {
            let regFnName = isReg6Entry ? "\(prefix)_reg6_\(fnId)" : "\(prefix)_reg_\(fnId)"
            out += "CH_AOT_FN \(noinl)ChAotRegRet \(regFnName)(\n"
            out += "    ChVmState * __restrict vm,\n"
            out += "    uint64_t * __restrict fregs,\n"
            out += "    uint64_t _clAndFn,\n"
            out += "    uint64_t _curThisVal,\n"
            out += "    uint64_t _a0,\n"
            out += "    uint64_t _a1,\n"
            out += "    uint64_t _a2,\n"
            if isReg6Entry {
                out += "    uint64_t _a3,\n"
                out += "    uint64_t _a4,\n"
                out += "    uint64_t _a5\n"
            } else {
                out += "    uint64_t _a3\n"
            }
            out += ") {\n"
            out += "    const uint32_t _curFnId = (uint32_t)(_clAndFn >> 32);\n"
            out += "    uint32_t _curClOff = (uint32_t)_clAndFn & ~7u;\n"
            out += "    int _frameInit = (int)(_clAndFn & 1u) << 1;\n"
            out += "    ChCallFrame *_callerFp = vm->fp;\n"
            out += "    ChCallFrame * __restrict fp = (_frameInit == 2) ? _callerFp : (_callerFp + 1);\n"
            out += "    ChFuncMeta * __restrict fm = &vm->funcs[_curFnId];\n"
            out += "    uint8_t * __restrict cage = vm->cageBase;\n"
            out += "    ChPic4 * __restrict ics = fm->ics;\n"
            out += "    const double * __restrict consts = fm->consts;\n"
            if isReg6Entry {
                out += "    (void)_a0; (void)_a1; (void)_a2; (void)_a3; (void)_a4; (void)_a5; (void)_curThisVal; (void)_curClOff; (void)_callerFp; (void)_frameInit; (void)fp; (void)fregs;\n"
            } else {
                out += "    (void)_a0; (void)_a1; (void)_a2; (void)_a3; (void)_curThisVal; (void)_curClOff; (void)_callerFp; (void)_frameInit; (void)fp; (void)fregs;\n"
            }
            if useLiveMask {
                out += "#define CH_ENSURE_FRAME() do { if (__builtin_expect(_frameInit == 0, 0)) { _frameInit = 1; fp->regs = fregs; fp->argPtr = NULL; fp->fnId = _curFnId; fp->closure = _curClOff; fp->thisVal = _curThisVal; fp->newTarget = CH_ETAG_UNDEFINED; fp->argc = 0u; fp->tryDepth = 0u; fp->pad = CH_FRAME_LIVE_MASK_FLAG; fp->savedIp = NULL; vm->aotDepth++; } } while (0)\n"
            } else {
                out += "#define CH_ENSURE_FRAME() do { if (__builtin_expect(_frameInit == 0, 0)) { _frameInit = 1; ch_aot_init_reg_frame(vm, fp, fregs, \(nregs)u, _curFnId, _curClOff, _curThisVal); } } while (0)\n"
            }
            out += setLiveMaskMacro
            out += "#define CH_RELOAD_THIS() do { _curThisVal = fp->thisVal; } while (0)\n"
            out += "#define CH_RET_OK(v_) do { uint64_t _rv_ = (v_); if (__builtin_expect(_frameInit == 1, 0)) { fp->pad = 0u; vm->aotDepth--; vm->fp = _callerFp; } return (ChAotRegRet){ CH_DISPATCH_OK, 0u, _rv_ }; } while (0)\n"
            out += "#define CH_RET_ST(s_) do { int32_t _rs_ = (s_); if (__builtin_expect(_frameInit == 1, 0)) { fp->pad = 0u; vm->aotDepth--; vm->fp = _callerFp; } return (ChAotRegRet){ _rs_, 0u, CH_ETAG_UNDEFINED }; } while (0)\n"
            for r in 0..<nregs {
                if r < paramCount {
                    out += "    uint64_t r\(r) = _a\(r);\n"
                } else {
                    out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
                }
            }
        } else {
            out += "CH_AOT_FN \(noinl)int32_t \(prefix)_fn_\(fnId)(ChVmState * __restrict vm, ChCallFrame * __restrict fp, uint64_t * __restrict outRet) {\n"
            out += "    const uint32_t _curFnId = fp->fnId;\n"
            out += "    uint32_t _curClOff = fp->closure;\n"
            out += "    ChFuncMeta * __restrict fm = &vm->funcs[_curFnId];\n"
            out += "    uint8_t * __restrict cage = vm->cageBase;\n"
            out += "    ChPic4 * __restrict ics = fm->ics;\n"
            out += "    const double * __restrict consts = fm->consts;\n"
            out += "    uint64_t * __restrict fregs = fp->regs;\n"
            out += "    (void)_curFnId; (void)_curClOff;\n"
            out += "#define CH_ENSURE_FRAME() ((void)0)\n"
            out += setLiveMaskMacro
            out += "#define CH_RELOAD_THIS() ((void)0)\n"
            if useLiveMask {
                out += "#define CH_RET_OK(v_) do { fp->pad = 0u; *outRet = (v_); return CH_DISPATCH_OK; } while (0)\n"
                out += "#define CH_RET_ST(s_) do { fp->pad = 0u; return (s_); } while (0)\n"
            } else {
                out += "#define CH_RET_OK(v_) do { *outRet = (v_); return CH_DISPATCH_OK; } while (0)\n"
                out += "#define CH_RET_ST(s_) return (s_)\n"
            }
            // Declare promoted scalar local registers so Clang keeps hot loop counters & values in CPU registers.
            // Only formal parameter registers (0..<numParams) carry incoming values from fregs[];
            // non-parameter locals always start as undefined. Non-promoted registers access fregs[] directly.
            for r in 0..<nregs {
                if scalarRegs.contains(r) {
                    if r < paramCount {
                        out += "    uint64_t r\(r) = fregs[\(r)];\n"
                    } else {
                        out += "    uint64_t r\(r) = CH_ETAG_UNDEFINED;\n"
                    }
                } else {
                    out += "#define r\(r) fregs[\(r)]\n"
                }
            }
        }
        // @ref LLP 0004#code-size-of-large-modules -- short code only where it cannot cost time
        let loopRanges = isLargeBundle ? Self.loopRanges(decodedInsts) : []
        let shortLoopRanges = loopRanges.filter { $0.count <= Self.shortLoopWords }
        let sharesExit = isLargeBundle && loopRanges.isEmpty && effectiveCodeCount > Self.smallFunctionWords
        if sharesExit {
            out += "    int32_t _exitSt;\n"
            out += "#define CH_LEAVE(s_) do { _exitSt = (s_); goto L_exit; } while (0)\n\n"
        } else {
            out += "#define CH_LEAVE(s_) do { if ((s_) == CH_DISPATCH_THROW) goto L_unwind_throw; CH_RET_ST(s_); } while (0)\n\n"
        }

        let unboxedSpec = unboxedSpecs[fnId]
        if let unboxedSpec {
            UnboxedNumOpt.emitEntryGuard(unboxedSpec, prefix: prefix, into: &out)
        }
        for tree in trees { out += "    uint32_t _noTree_\(tree.startPc) = 0u; (void)_noTree_\(tree.startPc);\n" }

        // Entry-guarded TypeScript `: number` parameter hints -> seed KnownNum dataflow.
        // If an untyped JS caller passes a non-number, fall back immediately to the C interpreter
        // (100% sound before any bytecode side effects occur).
        var seededNumParams = RegSet()
        var seededChecks: [String] = []
        if !fn.isTopLevel && fn.generatorKind == 0 && !fn.hasNonSimpleParams && nregs <= 256 {
            let hintCount = min(Int(fn.numParams), fn.paramTypeHints.count)
            for p in 0..<hintCount where fn.paramTypeHints[p] == .number {
                seededNumParams.insert(p)
                seededChecks.append("ch_is_number(r\(p))")
            }
        }
        if !seededChecks.isEmpty {
            out += "    /* TypeScript : number entry guard (seeds KnownNum; bails cleanly to interpreter on mismatch) */\n"
            out += "    if (__builtin_expect(!(\(seededChecks.joined(separator: " && "))), 0)) {\n"
            if isRegEntry {
                out += "        if (_frameInit == 0) { _frameInit = 1; ch_aot_init_reg_frame(vm, fp, fregs, \(nregs)u, _curFnId, _curClOff, _curThisVal); } else { fp->pad = 0u; }\n"
                for p in 0..<paramCount {
                    out += "        fregs[\(p)] = r\(p);\n"
                }
                out += "        vm->fp = fp;\n"
                out += "        uint64_t _igRet = CH_ETAG_UNDEFINED;\n"
                out += "        int32_t _igSt = ch_slow_dispatch_interpreted(vm, fp, &_igRet);\n"
                out += "        if (__builtin_expect(_frameInit == 1, 0)) { fp->pad = 0u; vm->aotDepth--; vm->fp = _callerFp; }\n"
                out += "        return (ChAotRegRet){ _igSt, 0u, _igRet };\n"
            } else {
                out += "        vm->fp = fp;\n"
                out += "        return ch_slow_dispatch_interpreted(vm, fp, outRet);\n"
            }
            out += "    }\n\n"
        }

        var hasPropCache = false
        var knownObjCandidates: [Int] = []
        var shapeViewGroupCount = 0
        var mayBeSra: Set<Int> = []

        // Helper lambdas for safepoint spill/reload. `mask` has only registers that are live there.
        func emitSpillMask(_ mask: RegSet, _ indent: String = "        ") {
            out += Self.spillCode(mask: mask, scalarRegs: scalarRegs, clearPropCache: hasPropCache, mayBeSra: mayBeSra, indent: indent)
        }

        func emitReloadMask(_ mask: RegSet, _ indent: String = "        ") {
            out += Self.reloadCode(mask: mask, scalarRegs: scalarRegs, indent: indent)
        }

        func emitCheckStatus(_ stVar: String, indent: String = "        ") {
            out += Self.checkStatusCode(stVar, indent: indent)
        }

        // Detect counted hot loops for unboxed/vectorized/hoisted C11 emission
        func hasFullInlineOps(at pc: Int) -> Bool {
            !isLargeBundle || (loopRanges.isEmpty ? effectiveCodeCount <= Self.smallFunctionWords : shortLoopRanges.contains { $0.contains(pc) })
        }
        let getElemFn = useCompactOps ? "ch_aot_get_elem_ol" : "ch_aot_get_elem"
        let setElemFn = useCompactOps ? "ch_aot_set_elem_ol" : "ch_aot_set_elem"
        func getGlobalFn(at pc: Int) -> String {
            useCompactOps ? "ch_aot_get_global_ol" : hasFullInlineOps(at: pc) ? "ch_aot_get_global" : "ch_aot_get_global_slim"
        }
        let setGlobalFn = useCompactOps ? "ch_aot_set_global_ol" : "ch_aot_set_global"
        var str3DoneAtPc: [Int: String] = [:]
        let stringSwitchChains: [Int: StringSwitchChain]
        if let lv = liveness, !rawStringSwitchChains.isEmpty {
            stringSwitchChains = rawStringSwitchChains.filter { _, sw in
                // Require tmpReg and condReg to be dead at every case target and fallthrough.
                for c in sw.cases {
                    guard let tIdx = pcToInstIdx[c.targetPc] else { return false }
                    if lv.liveIn[tIdx].contains(sw.tmpReg) || lv.liveIn[tIdx].contains(sw.condReg) { return false }
                }
                if let endIdx = pcToInstIdx[sw.endPc] {
                    if lv.liveIn[endIdx].contains(sw.tmpReg) || lv.liveIn[endIdx].contains(sw.condReg) { return false }
                }
                return true
            }
        } else {
            stringSwitchChains = [:]
        }
        let knownNums = computeKnownNums(
            insts: decodedInsts,
            nregs: nregs,
            catchPcs: catchPcs,
            initialKnownNums: seededNumParams
        )
        let allRegsMask = RegSet.all(count: nregs)
        let specializedLoops = LoopOpt.detectLoops(
            insts: decodedInsts,
            consts: fn.consts,
            atoms: module.atoms,
            inlineLeaves: inlineLeaves,
            inlineLeavesById: inlineLeavesById,
            propCandidates: calleeHints.propCandidates,
            unboxedSpecs: unboxedSpecs,
            paramTypeHints: fn.paramTypeHints,
            catchPcs: catchPcs,
            liveAtPc: { targetPc in
                guard let lv = liveness, let idx = pcToInstIdx[targetPc] else { return nil }
                var regs: [Int] = []
                lv.liveIn[idx].forEach { regs.append($0) }
                return regs
            },
            labelPcs: &labelPcs
        )
        for loop in specializedLoops.values {
            if case .delegatingArrayMethodLoop(let spec) = loop {
                for act in spec.actionLeaves where !act.isNoOp {
                    usedInlineLeafIds.insert(act.fnId)
                }
            }
        }
        // Snapshot real bytecode jump/catch targets before `detectFusedLiterals` adds synthetic
        // straight-line exit labels after object/array literals (so `regCalleeHint` and
        // `CallSpecOpt` stay intact across `f({ a, b })` and `f([1, 2])`).
        let preFusedLabelPcs = labelPcs
        // Detect fused object & array literal construction sequences (1 nursery bump, final shape/length directly)
        let fusedLiterals = detectFusedLiterals(insts: decodedInsts, module: module, closureTarget: { closureTargets.id(fn, $0) }, labelPcs: &labelPcs)
        let fusedOnlyExitPcs = labelPcs.subtracting(preFusedLabelPcs)
        // Detect allocating / global-accessing hot loops for zero-clobber LICM + unboxed int64 fast loop versioning
        var allocLoops = useFullScalarRegs
            ? AllocLoopOpt.detectLoops(
                insts: decodedInsts,
                consts: fn.consts,
                fusedLiterals: fusedLiterals,
                existingLoopPcs: Set(specializedLoops.keys),
                inlineLeaves: inlineLeaves,
                nregs: nregs,
                capturedVariables: false,
                labelPcs: &labelPcs
            )
            : [:]
        // Detect tiled 2D in-place numeric stencils (e.g. Gauss-Seidel relaxation)
        let gridStencils: [Int: GridStencilSpec] = if let lv = liveness, hasBackJump {
            GridStencilOpt.detectLoops(
                insts: decodedInsts,
                nregs: nregs,
                catchPcs: catchPcs,
                liveness: lv,
                pcToInstIdx: pcToInstIdx,
                labelPcs: &labelPcs
            )
        } else {
            [:]
        }
        // Detect untyped JS array inner/nested loops for PACKED_DOUBLE / PACKED_SV fast loop versioning
        let arrayLoops: [Int: ArrayLoopSpec] = if let lv = liveness, hasBackJump {
            ArrayLoopOpt.detectLoops(
                insts: decodedInsts,
                consts: fn.consts,
                atoms: module.atoms,
                nregs: nregs,
                existingLoopPcs: Set(specializedLoops.keys).union(allocLoops.keys),
                enclosingSkipPcs: Set(gridStencils.keys),
                catchPcs: catchPcs,
                liveness: lv,
                pcToInstIdx: pcToInstIdx,
                labelPcs: &labelPcs
            )
        } else {
            [:]
        }
        // Detect monomorphic object-array numeric loops (including 2-level nested physics/record loops)
        let objLoops: [Int: ObjLoopSpec] = if let lv = liveness, hasBackJump {
            ObjLoopOpt.detectLoops(
                insts: decodedInsts,
                consts: fn.consts,
                atoms: module.atoms,
                nregs: nregs,
                existingLoopPcs: Set(specializedLoops.keys).union(allocLoops.keys).union(arrayLoops.keys),
                catchPcs: catchPcs,
                liveness: lv,
                pcToInstIdx: pcToInstIdx,
                labelPcs: &labelPcs
            )
        } else {
            [:]
        }
        // Detect polymorphic pointer-chasing / object-graph loops (splay trees, BSTs, linked lists)
        let ptrLoops: [Int: PtrLoopSpec] = if let lv = liveness, hasBackJump {
            PtrLoopOpt.detectLoops(
                insts: decodedInsts,
                consts: fn.consts,
                nregs: nregs,
                existingLoopPcs: Set(specializedLoops.keys).union(allocLoops.keys).union(arrayLoops.keys).union(objLoops.keys).union(gridStencils.keys),
                catchPcs: catchPcs,
                liveness: lv,
                pcToInstIdx: pcToInstIdx,
                labelPcs: &labelPcs
            )
        } else {
            [:]
        }

        // The loops that no other pass has can use captured variables (all code of ES modules and of bundles does).
        if useFullScalarRegs, hasBackJump {
            var otherLoops = Set(specializedLoops.keys).union(allocLoops.keys).union(gridStencils.keys)
            otherLoops.formUnion(arrayLoops.keys)
            otherLoops.formUnion(objLoops.keys)
            otherLoops.formUnion(ptrLoops.keys)
            let capturedLoops = AllocLoopOpt.detectLoops(
                insts: decodedInsts,
                consts: fn.consts,
                fusedLiterals: fusedLiterals,
                existingLoopPcs: otherLoops,
                inlineLeaves: inlineLeaves,
                nregs: nregs,
                capturedVariables: true,
                labelPcs: &labelPcs
            )
            allocLoops.merge(capturedLoops) { old, _ in old }
        }
        otherLoops.numeric = Set(specializedLoops.keys).union(allocLoops.keys).union(gridStencils.keys).union(arrayLoops.keys).union(objLoops.keys)
        otherLoops.lists = Set(ptrLoops.keys)
        // What the function knows about values is also true after a tree, so that these labels keep the hints about calls.
        let treeOnlyPcs = Set(trees.flatMap(\.labels)).subtracting(labelPcs)
        labelPcs.formUnion(treeOnlyPcs)

        // Detect sunk-result + lazy-arg callsites (zero wrapper allocation, skip dead path concat)
        let sunkCallSites: [Int: SunkCallSite] = (useFullScalarRegs && (inlineLeaves.contains { $0.supportsSunkFastPath } || !sunkLoops.isEmpty))
            ? detectSunkCallSites(
                insts: decodedInsts,
                nregs: nregs,
                inlineLeaves: inlineLeaves,
                sunkLoops: sunkLoops,
                labelPcs: &labelPcs
            )
            : [:]
        // Detect integer `switch` chains (`LOAD_INT; STRICT_EQ; JMP_TRUE`) for O(1) C switch jump tables
        let intSwitchChains = detectIntSwitchChains(insts: decodedInsts, labelPcs: labelPcs)
        // Detect `if / else if` integer & string comparison cascades (`LOAD_INT/STR; EQ/STRICT_EQ; JMP_FALSE`)
        let intIfElseChains: [Int: IntIfElseChain]
        let strIfElseChains: [Int: StrIfElseChain]
        if let lv = liveness, !useCompactOps, catchPcs.isEmpty {
            intIfElseChains = detectIntIfElseChains(
                insts: decodedInsts,
                pcToInstIdx: pcToInstIdx,
                liveness: lv,
                blockedPcs: Set(intSwitchChains.keys).union(stringSwitchChains.keys),
                labelPcs: &labelPcs
            )
            strIfElseChains = detectStrIfElseChains(
                insts: decodedInsts,
                strings: module.strings,
                pcToInstIdx: pcToInstIdx,
                liveness: lv,
                blockedPcs: Set(intSwitchChains.keys).union(stringSwitchChains.keys).union(intIfElseChains.keys),
                labelPcs: &labelPcs
            )
        } else {
            intIfElseChains = [:]
            strIfElseChains = [:]
        }

        // Detect fused array iterator steps (`__ch_iter_step(iter, next)` + `.done` + branch + `.value`)
        // for zero-allocation, zero-spill AOT `for..of` loops (mirrors Dispatch.c `ch_fuse_iter_step`).
        let fusedIterSteps = detectFusedIterSteps(
            insts: decodedInsts,
            atoms: module.atoms,
            codeCount: fn.code.count,
            pcToInstIdx: pcToInstIdx,
            catchPcs: catchPcs,
            labelPcs: &labelPcs
        )
        let forOfLoops = detectForOfLoops(insts: decodedInsts, steps: fusedIterSteps, pcToInstIdx: pcToInstIdx, labelPcs: &labelPcs)
        for loop in forOfLoops.byStepPc.values.sorted(by: { $0.stepPc < $1.stepPc }) {
            out += "    uint64_t \(loop.state) = CH_FOR_OF_NONE;\n"
        }

        // Track static callee hints per callsite for O(1) targeted inline leaves and guarded direct calls.
        // Pre-scan all NEW_CLOSURE targets per register so loop headers (`labelPcs`) and prologue temp
        // reuses do not discard local function callee hints (every consumer guards on `_calleeFnId`).
        var regClosureTargets: [Int: [Int]] = [:]
        for ins in decodedInsts where ins.op == UInt32(CH_OP_NEW_CLOSURE.rawValue) {
            let r = ins.a
            let tid = closureTargets.id(fn, ins.bx)
            if r >= 0 && r < nregs && tid < compiled.count && compiled[tid] {
                var list = regClosureTargets[r] ?? []
                if !list.contains(tid) && list.count < 3 {
                    list.append(tid)
                    regClosureTargets[r] = list
                }
            }
        }
        var invariantCalleeHints: [Int: [Int]] = [:]
        for (r, tids) in regClosureTargets where tids.count <= 2 {
            invariantCalleeHints[r] = tids
        }

        var regCalleeHint: [Int: [Int]] = invariantCalleeHints
        var regGlobalName: [Int: String] = [:]
        var regPropName: [Int: String] = [:]
        /// The `GET_PROP` that made the value of a register with a name in `regPropName`.
        var regPropPc: [Int: Int] = [:]
        var regHintPc: [Int: Int] = [:]
        let firstJumpToLabel = Self.firstForwardJumps(decodedInsts, catchPcs: catchPcs)
        var builtinMethodReadPcs: Set<Int> = []
        var callCandidatesAtPc: [Int: [Int]] = [:]
        var callGlobalNameAtPc: [Int: String] = [:]
        var callPropNameAtPc: [Int: String] = [:]
        var applyTargetPropAtPc: [Int: String] = [:]
        var getPropClosureHintAtPc: Set<Int> = []
        var callMethodClosureHintAtPc: Set<Int> = []
        for ins in decodedInsts {
            if labelPcs.contains(ins.pc) && !fusedOnlyExitPcs.contains(ins.pc) && !treeOnlyPcs.contains(ins.pc) {
                // A value from before the first jump to this label is the same on all paths: `f(c ? a : b)`.
                let firstJump = firstJumpToLabel[ins.pc] ?? 0
                let isKept = { (reg: Int) in regHintPc[reg].map { $0 < firstJump } ?? false }
                regCalleeHint = invariantCalleeHints.merging(regCalleeHint.filter { isKept($0.key) }) { $1 }
                regGlobalName = regGlobalName.filter { isKept($0.key) }
                regPropName = regPropName.filter { isKept($0.key) }
            }
            regHintPc[ins.a] = ins.pc
            switch ins.op {
            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                regPropName.removeValue(forKey: ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < module.atoms.count {
                    let gName = module.atoms[atomIdx]
                    regGlobalName[ins.a] = gName
                    if let cands = calleeHints.globalCandidates[gName] {
                        regCalleeHint[ins.a] = cands
                    } else {
                        regCalleeHint.removeValue(forKey: ins.a)
                    }
                } else {
                    regGlobalName.removeValue(forKey: ins.a)
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_GET_PROP.rawValue):
                if regGlobalName[ins.b] != nil || regCalleeHint[ins.b] != nil {
                    getPropClosureHintAtPc.insert(ins.pc)
                }
                regGlobalName.removeValue(forKey: ins.a)
                let atomIdx = Int(ins.extAtom)
                if atomIdx < module.atoms.count {
                    let pName = module.atoms[atomIdx]
                    regPropName[ins.a] = pName
                    regPropPc[ins.a] = ins.pc
                    if let cands = calleeHints.propCandidates[pName] {
                        regCalleeHint[ins.a] = cands
                    } else {
                        regCalleeHint.removeValue(forKey: ins.a)
                    }
                } else {
                    regPropName.removeValue(forKey: ins.a)
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                regGlobalName.removeValue(forKey: ins.a)
                regPropName.removeValue(forKey: ins.a)
                let tid = closureTargets.id(fn, ins.bx)
                if tid < compiled.count && compiled[tid] {
                    regCalleeHint[ins.a] = [tid]
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_GET_UPVAL.rawValue):
                regGlobalName.removeValue(forKey: ins.a)
                regPropName.removeValue(forKey: ins.a)
                if let cands = calleeHints.upvalCandidates[fnId]?[ins.b] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_LOAD_CELL.rawValue):
                regGlobalName.removeValue(forKey: ins.a)
                regPropName.removeValue(forKey: ins.a)
                if let cands = calleeHints.cellReadCandidates[fnId]?[ins.pc] ?? regCalleeHint[ins.b] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_MOVE.rawValue):
                if let gName = regGlobalName[ins.b] {
                    regGlobalName[ins.a] = gName
                } else {
                    regGlobalName.removeValue(forKey: ins.a)
                }
                if let pName = regPropName[ins.b] {
                    regPropName[ins.a] = pName
                    regPropPc[ins.a] = regPropPc[ins.b]
                } else {
                    regPropName.removeValue(forKey: ins.a)
                }
                if let cands = regCalleeHint[ins.b] {
                    regCalleeHint[ins.a] = cands
                } else {
                    regCalleeHint.removeValue(forKey: ins.a)
                }
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue), UInt32(CH_OP_CONSTRUCT.rawValue):
                if ins.methodPc != nil, Int(ins.extAtom) < module.atoms.count {
                    let mName = module.atoms[Int(ins.extAtom)]
                    callPropNameAtPc[ins.pc] = mName
                    callCandidatesAtPc[ins.pc] = calleeHints.propCandidates[mName]
                } else if let cands = regCalleeHint[ins.b] {
                    callCandidatesAtPc[ins.pc] = cands
                }
                if (ins.op == UInt32(CH_OP_CALL.rawValue) || ins.op == UInt32(CH_OP_CONSTRUCT.rawValue)),
                   let gName = regGlobalName[ins.b] {
                    callGlobalNameAtPc[ins.pc] = gName
                }
                if (ins.op == UInt32(CH_OP_CALL_THIS.rawValue) || ins.op == UInt32(CH_OP_TAIL_CALL.rawValue)),
                   ins.methodPc == nil, let pName = regPropName[ins.b] {
                    callPropNameAtPc[ins.pc] = pName
                    if ins.op == UInt32(CH_OP_CALL_THIS.rawValue), Self.stringAndArrayMethods.contains(pName), let pc = regPropPc[ins.b] {
                        builtinMethodReadPcs.insert(pc)
                    }
                }
                regCalleeHint.removeValue(forKey: ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                regPropName.removeValue(forKey: ins.a)
            case UInt32(CH_OP_CALL_METHOD.rawValue):
                if regGlobalName[ins.b] != nil || regCalleeHint[ins.b] != nil {
                    callMethodClosureHintAtPc.insert(ins.pc)
                }
                let atomIdx = Int(ins.extAtom)
                if atomIdx < module.atoms.count {
                    let mName = module.atoms[atomIdx]
                    if let cands = calleeHints.propCandidates[mName] {
                        callCandidatesAtPc[ins.pc] = cands
                    }
                    if mName == "apply", let pName = regPropName[ins.b] {
                        applyTargetPropAtPc[ins.pc] = pName
                    }
                }
                regCalleeHint.removeValue(forKey: ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                regPropName.removeValue(forKey: ins.a)
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
                 UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                 UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_SET_CL_UPVAL.rawValue),
                 UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                 UInt32(CH_OP_SET_PROTO.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue),
                 UInt32(CH_OP_SWITCH_STR.rawValue):
                break
            default:
                regCalleeHint.removeValue(forKey: ins.a)
                regGlobalName.removeValue(forKey: ins.a)
                regPropName.removeValue(forKey: ins.a)
            }
        }
        // Strict code reads the method first when the arguments have side effects: `text.charCodeAt(i++)`.
        // @ref LLP 0004#method-reads-before-arguments -- the hint only selects the first lookup
        if useCompactOps { builtinMethodReadPcs.removeAll() }

        // Detect zero-allocation `fn.apply(thisArg, arguments)` OR read-only virtual `arguments`
        // (`arguments.length` / `arguments[i]`, including immutable local aliases like `var a = arguments`)
        // when prologue `LOAD_ARGUMENTS rArgs, 0xffff` never escapes and no formal parameter is mutated.
        var skippedPrologueArgs: (pc: Int, origReg: Int)? = nil
        var fusedApplyAtPc: [Int: (origArgsReg: Int, argsReg: Int, startInstIdx: Int, callInstIdx: Int)] = [:]
        var virtualArgRegs: Set<Int> = []
        if let lv = liveness,
           let firstIns = decodedInsts.first,
           firstIns.op == UInt32(CH_OP_LOAD_ARGUMENTS.rawValue),
           firstIns.bx == 0xffff {
            let argsReg = firstIns.a
            var safe = true
            var foundApplySites: [(startIdx: Int, callIdx: Int)] = []
            for i in 1..<decodedInsts.count {
                let ins = decodedInsts[i]
                for p in 0..<Int(fn.numParams) {
                    if lv.defs[i].contains(p) { safe = false; break }
                }
                if !safe { break }
                if lv.defs[i].contains(argsReg) { safe = false; break }
                if !lv.uses[i].contains(argsReg) { continue }
                if ins.op == UInt32(CH_OP_MOVE.rawValue),
                   ins.b == argsReg,
                   i + 1 < decodedInsts.count {
                    let nextIns = decodedInsts[i + 1]
                    if !labelPcs.contains(nextIns.pc),
                       nextIns.op == UInt32(CH_OP_CALL_METHOD.rawValue),
                       nextIns.c == 2,
                       Int(nextIns.extAtom) < module.atoms.count,
                       module.atoms[Int(nextIns.extAtom)] == "apply",
                       ins.a == nextIns.b + 2,
                       ins.a != nextIns.b && ins.a != nextIns.b + 1,
                       !lv.liveOut[i + 1].contains(ins.a) {
                        foundApplySites.append((startIdx: i, callIdx: i + 1))
                        continue
                    }
                }
                if ins.op == UInt32(CH_OP_CALL_METHOD.rawValue),
                   ins.c == 2,
                   Int(ins.extAtom) < module.atoms.count,
                   module.atoms[Int(ins.extAtom)] == "apply",
                   argsReg == ins.b + 2,
                   argsReg != ins.b && argsReg != ins.b + 1 {
                    foundApplySites.append((startIdx: i, callIdx: i))
                    continue
                }
                safe = false
                break
            }
            if safe && !foundApplySites.isEmpty {
                skippedPrologueArgs = (pc: firstIns.pc, origReg: argsReg)
                for site in foundApplySites {
                    let startPc = decodedInsts[site.startIdx].pc
                    let dstArgsReg = decodedInsts[site.callIdx].b + 2
                    fusedApplyAtPc[startPc] = (origArgsReg: argsReg, argsReg: dstArgsReg, startInstIdx: site.startIdx, callInstIdx: site.callIdx)
                }
            } else {
                // Check read-only virtual `arguments`: `arguments` (and local aliases defined only
                // by `LOAD_UNDEFINED` / `MOVE` from `virtualArgRegs`) is only ever consumed by
                // `GET_LENGTH` and `GET_ELEM` (as receiver, never as key), and no formal param is mutated.
                var roSafe = true
                for i in 1..<decodedInsts.count {
                    for p in 0..<Int(fn.numParams) {
                        if lv.defs[i].contains(p) { roSafe = false; break }
                    }
                    if !roSafe { break }
                    if lv.defs[i].contains(argsReg) { roSafe = false; break }
                }
                if roSafe {
                    var aliases: Set<Int> = [argsReg]
                    var changed = true
                    while changed {
                        changed = false
                        for i in 1..<decodedInsts.count {
                            let ins = decodedInsts[i]
                            if ins.op == UInt32(CH_OP_MOVE.rawValue),
                               aliases.contains(ins.b),
                               !aliases.contains(ins.a),
                               ins.a >= Int(fn.numParams) {
                                // Verify every def of ins.a is LOAD_IMM(undefined) or MOVE from aliases.
                                var aliasOk = true
                                for j in 1..<decodedInsts.count where lv.defs[j].contains(ins.a) {
                                    let dj = decodedInsts[j]
                                    if dj.op == UInt32(CH_OP_LOAD_IMM.rawValue) && dj.a == ins.a && dj.b == 0 {
                                        continue
                                    }
                                    if dj.op == UInt32(CH_OP_MOVE.rawValue) && dj.a == ins.a && aliases.contains(dj.b) {
                                        continue
                                    }
                                    aliasOk = false
                                    break
                                }
                                if aliasOk {
                                    aliases.insert(ins.a)
                                    changed = true
                                }
                            }
                        }
                    }
                    var foundReadSite = false
                    for i in 1..<decodedInsts.count {
                        let ins = decodedInsts[i]
                        let usesAlias = aliases.contains { lv.uses[i].contains($0) }
                        if !usesAlias { continue }
                        if ins.op == UInt32(CH_OP_MOVE.rawValue),
                           aliases.contains(ins.b),
                           aliases.contains(ins.a) {
                            continue
                        }
                        if ins.op == UInt32(CH_OP_GET_LENGTH.rawValue),
                           aliases.contains(ins.b),
                           !aliases.contains(ins.a) {
                            foundReadSite = true
                            continue
                        }
                        if ins.op == UInt32(CH_OP_GET_ELEM.rawValue),
                           aliases.contains(ins.b),
                           !aliases.contains(ins.c),
                           !aliases.contains(ins.a) {
                            foundReadSite = true
                            continue
                        }
                        roSafe = false
                        break
                    }
                    if roSafe && foundReadSite {
                        skippedPrologueArgs = (pc: firstIns.pc, origReg: argsReg)
                        virtualArgRegs = aliases
                    }
                }
            }
        }

        if !sunkCallSites.isEmpty && !sunkLoops.isEmpty {
            out += "    \(prefix)_SunkPlanCache _sunkPlanCache;\n"
            out += "    memset(&_sunkPlanCache, 0, sizeof(_sunkPlanCache));\n"
            out += "    (void)_sunkPlanCache;\n"
        }

        // Detect non-escaping object-literal argument callsites (`f({ a, b })` -> zero allocation).
        let sunkArgSites: [Int: SunkArgCallSite]
        if let lv = liveness, !useCompactOps, !sunkArgCallees.isEmpty, catchPcs.isEmpty {
            let blockedSunk = Set(specializedLoops.keys)
                .union(allocLoops.keys).union(arrayLoops.keys)
                .union(objLoops.keys).union(ptrLoops.keys).union(gridStencils.keys)
                .union(sunkCallSites.keys).union(fusedIterSteps.keys)
                .union(intSwitchChains.keys).union(stringSwitchChains.keys)
                .union(intIfElseChains.keys).union(strIfElseChains.keys)
                .union(fusedApplyAtPc.keys)
            sunkArgSites = CallSpecOpt.detectCallSites(
                insts: decodedInsts,
                module: module,
                callees: sunkArgCallees,
                callCandidatesAtPc: callCandidatesAtPc,
                liveness: lv,
                jumpTargets: preFusedLabelPcs,
                labelPcs: &labelPcs,
                blockedPcs: blockedSunk
            )
            for site in sunkArgSites.values {
                for cid in site.candidateCalleeIds { usedSunkArgCalleeIds.insert(cid) }
            }
        } else {
            sunkArgSites = [:]
        }

        // Bitmask-gated pure own-property & repeated global-path CSE (100% sound via `_propValidMask`):
        // only populated on `_hit == 1` fast data-property PIC hits (never getters/setters/Proxies),
        // cleared at every GC safepoint / slow path / mutating op / backward jump target.
        var propSlotByKey: [UInt64: Int] = [:]
        var propSlotByPath: [[UInt32]: Int] = [:]
        var propPathAtPc: [Int: (slot: Int, parentSlot: Int?)] = [:]
        var propMaskByObjReg = [UInt32](repeating: 0, count: nregs)
        var propMaskByAtom: [UInt32: UInt32] = [:]
        var propSlotCount = 0
        if useFullScalarRegs && !useCompactOps && catchPcs.isEmpty && liveness != nil && nregs <= 40 &&
           inlineLeavesById[fnId] == nil && ctorLeavesById[fnId] == nil {
            var getCounts: [UInt64: Int] = [:]
            var setKeys: Set<UInt64> = []
            var orderedKeys: [UInt64] = []
            // Also detect repeated chained paths from a global or captured variable (e.g.
            // `Flog.RayTracer.Vector.prototype`) across different temporary registers within the same
            // CSE-valid segment (between control-flow labels and property/variable writes).
            var scanRegPath: [Int: [UInt32]] = [:]
            var pathAtPc: [Int: [UInt32]] = [:]
            var pathCounts: [[UInt32]: Int] = [:]
            var segPathCounts: [[UInt32]: Int] = [:]
            var maxSegPathCounts: [[UInt32]: Int] = [:]
            var orderedPaths: [[UInt32]] = []
            func countPath(_ p: [UInt32], at pc: Int) {
                pathAtPc[pc] = p
                if pathCounts[p] == nil { orderedPaths.append(p) }
                pathCounts[p, default: 0] += 1
                let sc = (segPathCounts[p] ?? 0) + 1
                segPathCounts[p] = sc
                if sc > (maxSegPathCounts[p] ?? 0) { maxSegPathCounts[p] = sc }
            }
            for (idx, ins) in decodedInsts.enumerated() {
                if labelPcs.contains(ins.pc) {
                    scanRegPath.removeAll(keepingCapacity: true)
                    segPathCounts.removeAll(keepingCapacity: true)
                }
                if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                    let key = (UInt64(ins.b) << 32) | UInt64(ins.extAtom)
                    if getCounts[key] == nil { orderedKeys.append(key) }
                    getCounts[key, default: 0] += 1
                    if let parent = scanRegPath[ins.b], parent.count < 4 {
                        let p = parent + [ins.extAtom]
                        scanRegPath[ins.a] = p
                        countPath(p, at: ins.pc)
                    } else {
                        scanRegPath.removeValue(forKey: ins.a)
                    }
                } else if ins.op == UInt32(CH_OP_SET_PROP.rawValue) {
                    let key = (UInt64(ins.a) << 32) | UInt64(ins.extAtom)
                    setKeys.insert(key)
                    scanRegPath.removeAll(keepingCapacity: true)
                    segPathCounts.removeAll(keepingCapacity: true)
                } else if ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue) {
                    let p = [ins.extAtom]
                    scanRegPath[ins.a] = p
                    countPath(p, at: ins.pc)
                } else if ins.op == UInt32(CH_OP_GET_UPVAL.rawValue) {
                    // The path starts at the variable: at this read, or at the read of its cell.
                    let p = [Self.capturedVariableRoot | UInt32(ins.b)]
                    scanRegPath[ins.a] = p
                    let readsCell = idx + 1 < decodedInsts.count && decodedInsts[idx + 1].b == ins.a &&
                        decodedInsts[idx + 1].op == UInt32(CH_OP_LOAD_CELL.rawValue)
                    if !readsCell { countPath(p, at: ins.pc) }
                } else if ins.op == UInt32(CH_OP_LOAD_CELL.rawValue) {
                    if let p = scanRegPath[ins.b], p.count == 1, p[0] & Self.capturedVariableRoot != 0 {
                        scanRegPath[ins.a] = p
                        countPath(p, at: ins.pc)
                    } else {
                        scanRegPath.removeValue(forKey: ins.a)
                    }
                } else if ins.op == UInt32(CH_OP_MOVE.rawValue) {
                    if let p = scanRegPath[ins.b] { scanRegPath[ins.a] = p } else { scanRegPath.removeValue(forKey: ins.a) }
                } else {
                    switch ins.op {
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                         UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                         UInt32(CH_OP_RET.rawValue):
                        break
                    case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                         UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                         UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_NEW_OBJECT.rawValue),
                         UInt32(CH_OP_NEW_ARRAY.rawValue), UInt32(CH_OP_NEW_OBJ_BUF.rawValue),
                         UInt32(CH_OP_NEW_ARR_BUF.rawValue), UInt32(CH_OP_ADD.rawValue),
                         UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
                         UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                         UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_NOT.rawValue),
                         UInt32(CH_OP_BIT_NOT.rawValue), UInt32(CH_OP_BIT_AND.rawValue),
                         UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                         UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue),
                         UInt32(CH_OP_USHR.rawValue), UInt32(CH_OP_INC_REG.rawValue),
                         UInt32(CH_OP_DEC_REG.rawValue), UInt32(CH_OP_LT.rawValue),
                         UInt32(CH_OP_LE.rawValue), UInt32(CH_OP_GT.rawValue),
                         UInt32(CH_OP_GE.rawValue), UInt32(CH_OP_EQ.rawValue),
                         UInt32(CH_OP_NEQ.rawValue), UInt32(CH_OP_STRICT_EQ.rawValue),
                         UInt32(CH_OP_STRICT_NEQ.rawValue), UInt32(CH_OP_TYPEOF.rawValue),
                         UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue):
                        scanRegPath.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_CONSTRUCT.rawValue):
                        scanRegPath.removeValue(forKey: ins.a)
                    case UInt32(CH_OP_CALL_METHOD.rawValue), UInt32(CH_OP_CALL.rawValue),
                         UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                        // Only pure FastLeaf calls preserve `_propValidMask`; conservatively
                        // keep segment counts across calls that match a non-mutating leaf.
                        let hasPureLeaf: Bool
                        if let cands = callCandidatesAtPc[ins.pc],
                           cands.contains(where: { if let l = inlineLeavesById[$0] { return !l.mutatesExisting }; return false }) {
                            hasPureLeaf = true
                        } else {
                            hasPureLeaf = false
                        }
                        scanRegPath.removeValue(forKey: ins.a)
                        if !hasPureLeaf { segPathCounts.removeAll(keepingCapacity: true) }
                    default:
                        scanRegPath.removeAll(keepingCapacity: true)
                        segPathCounts.removeAll(keepingCapacity: true)
                    }
                }
            }
            for key in orderedKeys {
                let g = getCounts[key] ?? 0
                if g >= 2 || (g >= 1 && setKeys.contains(key)) {
                    guard propSlotCount < 12 else { break }
                    let slot = propSlotCount
                    propSlotCount += 1
                    propSlotByKey[key] = slot
                    let bit: UInt32 = 1 << UInt32(slot)
                    let objR = Int(key >> 32)
                    let atom = UInt32(key & 0xffff_ffff)
                    if objR >= 0 && objR < nregs { propMaskByObjReg[objR] |= bit }
                    propMaskByAtom[atom, default: 0] |= bit
                }
            }
            // Allocate path slots for global roots and multi-segment global chains that repeat within the
            // same CSE-valid segment (`maxSegPathCounts >= 2`), together with ancestor prefixes so each
            // step verifies parent purity via `_propValidMask`.
            var wantedPaths = Set<[UInt32]>()
            // The read of a captured variable is as fast as a check of the cache, so it gets a slot only as a parent.
            for p in orderedPaths where (maxSegPathCounts[p] ?? 0) >= 2 && (p.count > 1 || p[0] & Self.capturedVariableRoot == 0) {
                for len in 1...p.count {
                    wantedPaths.insert(Array(p.prefix(len)))
                }
            }
            if !wantedPaths.isEmpty {
                let sortedWanted = orderedPaths.filter { wantedPaths.contains($0) }.sorted {
                    if $0.count != $1.count { return $0.count < $1.count }
                    return (pathCounts[$0] ?? 0) > (pathCounts[$1] ?? 0)
                }
                for p in sortedWanted {
                    guard propSlotCount < 24 else { break }
                    if p.count >= 2 && propSlotByPath[Array(p.dropLast())] == nil { continue }
                    let slot = propSlotCount
                    propSlotCount += 1
                    propSlotByPath[p] = slot
                    let bit: UInt32 = 1 << UInt32(slot)
                    for atom in p {
                        propMaskByAtom[atom, default: 0] |= bit
                    }
                }
                for (ppc, p) in pathAtPc {
                    if let slot = propSlotByPath[p] {
                        let parentSlot = p.count >= 2 ? propSlotByPath[Array(p.dropLast())] : nil
                        propPathAtPc[ppc] = (slot: slot, parentSlot: parentSlot)
                    }
                }
            }
        }
        hasPropCache = propSlotCount > 0
        for pc in allocLoops.keys.sorted() { AllocLoopOpt.emitRetryState(loopTopPc: pc, into: &out) }
        if hasPropCache {
            out += "    uint32_t _propValidMask = 0u;\n"
            for k in 0..<propSlotCount {
                out += "    uint64_t _pcv_\(k) = CH_ETAG_UNDEFINED;\n"
            }
            out += "    (void)_propValidMask;\n"
        }
        var mayBeCached: Set<Int> = []
        // A captured variable is the start of a property path. The slot tells the next step that nothing
        // cleared the cache since this read. A write of a cell clears the cache.
        func emitCapturedPathRoot(at pc: Int, reg: Int) {
            guard let slot = propPathAtPc[pc]?.slot else { return }
            out += "        _pcv_\(slot) = r\(reg); _propValidMask |= \(UInt32(1) << UInt32(slot))u;\n"
        }
        var lastCallWasPureFast = false

        // Planned multi-field shape-view spans (module-wide layout inference + runtime PIC verifier):
        // collapses repeated own-inline reads & writes on one object register to ONE shape check.
        var svSpansByStartPc: [Int: [PlannedShapeViewSpan]] = [:]
        var svAccessAtPc: [Int: (groupId: Int, slot: Int)] = [:]
        var svGroupObjReg: [Int] = []
        var svEntryGroupIds = Set<Int>()
        if !useCompactOps && !plannedLayouts.layouts.isEmpty && !decodedInsts.isEmpty {
            var svBlocked = Set<Int>()
            for k in gridStencils.keys { svBlocked.insert(k) }
            for k in specializedLoops.keys { svBlocked.insert(k) }
            for k in allocLoops.keys { svBlocked.insert(k) }
            for k in arrayLoops.keys { svBlocked.insert(k) }
            for k in objLoops.keys { svBlocked.insert(k) }
            for k in ptrLoops.keys { svBlocked.insert(k) }
            for k in sunkCallSites.keys { svBlocked.insert(k) }
            for (_, fl) in fusedLiterals {
                let range: Range<Int> = switch fl {
                case .object(let s, let e, _, _, _): s..<e
                case .doubleArray(let s, let e, _, _, _): s..<e
                case .svArray(let s, let e, _, _, _): s..<e
                case .closure(let s, let e, _, _, _, _, _): s..<e
                }
                for p in range { svBlocked.insert(p) }
            }
            for (_, site) in sunkArgSites {
                for p in site.startPc..<site.endPc { svBlocked.insert(p) }
            }
            for (_, sw) in intSwitchChains {
                for p in sw.startPc..<sw.endPc { svBlocked.insert(p) }
            }
            for (_, sw) in stringSwitchChains {
                for p in sw.startPc..<sw.endPc { svBlocked.insert(p) }
            }
            for k in intIfElseChains.keys { svBlocked.insert(k) }
            for k in strIfElseChains.keys { svBlocked.insert(k) }
            for (_, fis) in fusedIterSteps {
                for p in fis.callPc..<fis.endPc { svBlocked.insert(p) }
            }
            for (_, fa) in fusedApplyAtPc {
                let sPc = decodedInsts[fa.startInstIdx].pc
                let ePc = decodedInsts[fa.callInstIdx].pc + decodedInsts[fa.callInstIdx].len
                for p in sPc..<ePc { svBlocked.insert(p) }
            }
            var pureCallPcs = Set<Int>()
            for ins in decodedInsts where ins.op == UInt32(CH_OP_CALL_METHOD.rawValue) {
                let atomIdx = Int(ins.extAtom)
                if atomIdx < module.atoms.count {
                    let mName = module.atoms[atomIdx]
                    if let cands = calleeHints.propCandidates[mName], !cands.isEmpty,
                       cands.allSatisfy({ inlineLeavesById[$0] != nil }) {
                        pureCallPcs.insert(ins.pc)
                    } else if ["sqrt", "abs", "floor", "ceil", "trunc", "round", "sin", "cos", "log", "exp", "clz32", "min", "max", "pow", "atan2", "imul", "charCodeAt"].contains(mName) {
                        pureCallPcs.insert(ins.pc)
                    }
                }
            }
            let svResult = PlannedShapeViewPlanner.detectSpans(
                insts: decodedInsts,
                numParams: paramCount,
                module: module,
                layouts: plannedLayouts,
                labelPcs: labelPcs,
                blockedPcs: svBlocked,
                getPropClosureHintAtPc: getPropClosureHintAtPc,
                pureCallPcs: pureCallPcs,
                liveness: liveness
            )
            svSpansByStartPc = svResult.spansByStartPc
            svAccessAtPc = svResult.accessAtPc
            svGroupObjReg = svResult.groupObjReg
            svEntryGroupIds = svResult.entryGroupIds
            shapeViewGroupCount = svResult.groupCount
            for sg in 0..<shapeViewGroupCount {
                out += "    uint32_t _svOff_\(sg) = 0u; uint8_t _svFl_\(sg) = 0u; (void)_svOff_\(sg); (void)_svFl_\(sg);\n"
            }
        }

        // Intra-block repeated-object GET_PROP deduplication: for consecutive non-mutating
        // property reads on the same object register within one basic block, validate
        // `(off, sh)` once via `ch_aot_get_prop_mega_capture_obj` and reuse via
        // `ch_aot_get_prop_mega_known_obj` (zeroed inside every cold `emitSpillMask`).
        var captureKnownObjPcs: Set<Int> = []
        var useKnownObjPcs: Set<Int> = []
        if !useCompactOps && !decodedInsts.isEmpty {
            var spanReads: [Int: [Int]] = [:]
            var candSet: Set<Int> = []
            func flushKnownSpan(_ reg: Int) {
                if let pcs = spanReads.removeValue(forKey: reg), pcs.count >= 2 {
                    if candSet.contains(reg) || candSet.count < 6 {
                        candSet.insert(reg)
                        captureKnownObjPcs.insert(pcs[0])
                        for k in 1..<pcs.count {
                            useKnownObjPcs.insert(pcs[k])
                        }
                    }
                }
            }
            func flushAllKnownSpans() {
                for reg in Array(spanReads.keys) {
                    flushKnownSpan(reg)
                }
                spanReads.removeAll(keepingCapacity: true)
            }
            for (i, ins) in decodedInsts.enumerated() {
                let ipc = ins.pc
                if labelPcs.contains(ipc) || gridStencils[ipc] != nil || specializedLoops[ipc] != nil ||
                   allocLoops[ipc] != nil || arrayLoops[ipc] != nil || objLoops[ipc] != nil || ptrLoops[ipc] != nil ||
                   fusedLiterals[ipc] != nil || sunkCallSites[ipc] != nil || intSwitchChains[ipc] != nil ||
                   stringSwitchChains[ipc] != nil || fusedIterSteps[ipc] != nil || fusedApplyAtPc[ipc] != nil {
                    flushAllKnownSpans()
                }
                if ins.op == UInt32(CH_OP_GET_PROP.rawValue) {
                    let atomName: String? = Int(ins.extAtom) < module.atoms.count ? module.atoms[Int(ins.extAtom)] : nil
                    let isPlainMega = atomName != "prototype" && !getPropClosureHintAtPc.contains(ipc) &&
                        !methodReadPcs.contains(ipc) && !builtinMethodReadPcs.contains(ipc)
                    let pKey = (UInt64(ins.b) << 32) | UInt64(ins.extAtom)
                    let isCachedProp = hasPropCache && (propSlotByKey[pKey] != nil || propPathAtPc[ipc] != nil)
                    let isShapeView = svAccessAtPc[ipc] != nil
                    if isPlainMega && !isCachedProp && !isShapeView {
                        if spanReads[ins.b] != nil {
                            spanReads[ins.b]!.append(ipc)
                        } else if ins.a != ins.b {
                            spanReads[ins.b] = [ipc]
                        }
                    }
                    flushKnownSpan(ins.a)
                    continue
                }
                switch ins.op {
                case UInt32(CH_OP_NOP.rawValue):
                    break
                case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                     UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                     UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_MOVE.rawValue),
                     UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                     UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                     UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                     UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                     UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                     UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                     UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                     UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                     UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                     UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                     UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_GET_ELEM.rawValue),
                     UInt32(CH_OP_GET_LENGTH.rawValue), UInt32(CH_OP_GET_GLOBAL.rawValue),
                     UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
                    if let lv = liveness {
                        lv.defs[i].forEach { flushKnownSpan($0) }
                    } else {
                        flushKnownSpan(ins.a)
                    }
                default:
                    flushAllKnownSpans()
                }
            }
            flushAllKnownSpans()
            knownObjCandidates = candSet.sorted()
            for kr in knownObjCandidates {
                out += "    uint32_t _koOff_\(kr) = 0u, _koSh_\(kr) = 0u; (void)_koOff_\(kr); (void)_koSh_\(kr);\n"
            }
        }
        if knownObjCandidates.isEmpty && shapeViewGroupCount == 0 {
            out += "#define CH_CLEAR_OBJ_CACHES() ((void)0)\n"
        } else {
            var clearParts: [String] = []
            for kr in knownObjCandidates { clearParts.append("_koOff_\(kr) = 0u;") }
            for sg in 0..<shapeViewGroupCount { clearParts.append("_svOff_\(sg) = 0u;") }
            out += "#define CH_CLEAR_OBJ_CACHES() do { \(clearParts.joined(separator: " ")) } while (0)\n"
        }

        // Per-function Return-Value SRA plan for fixed-layout 2-to-4-field numeric constructors.
        let sraPlan: SraFunctionPlan? = {
            guard !useCompactOps && !sraModule.isEmpty, let lv = liveness, catchPcs.isEmpty && nregs <= 64 else { return nil }
            var sraBlocked = Set<Int>()
            for k in gridStencils.keys { sraBlocked.insert(k) }
            for k in specializedLoops.keys { sraBlocked.insert(k) }
            for k in allocLoops.keys { sraBlocked.insert(k) }
            for k in arrayLoops.keys { sraBlocked.insert(k) }
            for k in objLoops.keys { sraBlocked.insert(k) }
            for k in ptrLoops.keys { sraBlocked.insert(k) }
            for k in sunkCallSites.keys { sraBlocked.insert(k) }
            for (_, fl) in fusedLiterals {
                let range: Range<Int> = switch fl {
                case .object(let s, let e, _, _, _): s..<e
                case .doubleArray(let s, let e, _, _, _): s..<e
                case .svArray(let s, let e, _, _, _): s..<e
                case .closure(let s, let e, _, _, _, _, _): s..<e
                }
                for p in range { sraBlocked.insert(p) }
            }
            for (_, site) in sunkArgSites { for p in site.startPc..<site.endPc { sraBlocked.insert(p) } }
            for (_, sw) in intSwitchChains { for p in sw.startPc..<sw.endPc { sraBlocked.insert(p) } }
            for (_, sw) in stringSwitchChains { for p in sw.startPc..<sw.endPc { sraBlocked.insert(p) } }
            for k in intIfElseChains.keys { sraBlocked.insert(k) }
            for k in strIfElseChains.keys { sraBlocked.insert(k) }
            for (_, fis) in fusedIterSteps { for p in fis.callPc..<fis.endPc { sraBlocked.insert(p) } }
            for (_, fa) in fusedApplyAtPc {
                let sPc = decodedInsts[fa.startInstIdx].pc
                let ePc = decodedInsts[fa.callInstIdx].pc + decodedInsts[fa.callInstIdx].len
                for p in sPc..<ePc { sraBlocked.insert(p) }
            }
            return ReturnSraOpt.planFunction(
                insts: decodedInsts,
                module: module,
                liveness: lv,
                scalarRegs: scalarRegs,
                sraModule: sraModule,
                inlineLeavesById: inlineLeavesById,
                directCandidatesAtPc: { ins in callCandidatesAtPc[ins.pc] ?? [] },
                blockedPcs: sraBlocked,
                hasCatch: !catchPcs.isEmpty
            )
        }()
        if let sp = sraPlan {
            out += "    ChSraTuple _sraSlots[\(sp.slotCount)];\n"
            for si in 0..<sp.slotCount {
                out += "    _sraSlots[\(si)].layout = 0u;\n"
            }
            let numTr = sp.trackedRegs.count
            let regIdsInit = sp.trackedRegs.map { "\($0)u" }.joined(separator: ", ")
            out += "    uint8_t _sraRefs[\(numTr)] = { 0 };\n"
            out += "    static const uint8_t _sraRegIds[\(numTr)] = { \(regIdsInit) };\n"
            for (ti, tr) in sp.trackedRegs.enumerated() {
                out += "#define _sraRef_\(tr) _sraRefs[\(ti)]\n"
            }
            // `_lm` has the registers that are live at the site. The compiler evaluates the conditions.
            let allScalarBits = UInt32(truncatingIfNeeded: scalarRegs.w0 & 0x7fff_ffff)
            var spillLiveStr = ""
            scalarRegs.forEach { r in spillLiveStr += "if ((((_lm) >> \(r)) & 1u) != 0u) fregs[\(r)] = r\(r); " }
            var reloadLiveStr = ""
            scalarRegs.forEach { r in reloadLiveStr += "if ((((_lm) >> \(r)) & 1u) != 0u) r\(r) = fregs[\(r)]; " }
            let liveMaskStr = "CH_SET_LIVE_MASK((uint32_t)(_lm) & \(allScalarBits)u);"
            let clearPcStr = hasPropCache ? "_propValidMask = 0u; " : ""
            out += "#define CH_SRA_MAT_SLOT_R(_lm, _ms, _ctorRegIdx, _extraRoot) do { \\\n"
            out += "    uint32_t _mIdx = (uint32_t)(_ms); \\\n"
            out += "    CH_CLEAR_OBJ_CACHES(); \(clearPcStr)CH_ENSURE_FRAME(); \(liveMaskStr) \(spillLiveStr)vm->fp = fp; \\\n"
            out += "    int32_t _mSt = \(prefix)_sra_mat_slot_frame(vm, fp, _curFnId - \(fnId)u, \(nregs)u, _sraSlots, _sraRefs, _sraRegIds, \(numTr)u, _mIdx, (uint32_t)(_ctorRegIdx), (_extraRoot)); \\\n"
            out += "    cage = vm->cageBase; _curClOff = fp->closure; CH_RELOAD_THIS(); \(reloadLiveStr) \\\n"
            out += "    if (__builtin_expect(_mSt != CH_DISPATCH_OK, 0)) CH_LEAVE(_mSt); \\\n"
            out += "} while (0)\n"
            out += "#define CH_SRA_MAT_SLOT(_lm, _ms, _ctorRegIdx) CH_SRA_MAT_SLOT_R(_lm, (_ms), (_ctorRegIdx), NULL)\n"
            let anyRefExpr = (0..<numTr).map { "_sraRefs[\($0)]" }.joined(separator: " | ")
            out += "#define CH_SRA_MAT_ALL(_lm) do { \\\n"
            out += "    if (__builtin_expect((\(anyRefExpr)) != 0u, 0)) { \\\n"
            out += "        CH_CLEAR_OBJ_CACHES(); \(clearPcStr)CH_ENSURE_FRAME(); \(liveMaskStr) \(spillLiveStr)vm->fp = fp; \\\n"
            out += "        int32_t _mSt = \(prefix)_sra_mat_all_frame(vm, fp, _curFnId - \(fnId)u, \(nregs)u, _sraSlots, _sraRefs, _sraRegIds, \(numTr)u, (_lm), NULL); \\\n"
            out += "        cage = vm->cageBase; _curClOff = fp->closure; CH_RELOAD_THIS(); \(reloadLiveStr) \\\n"
            out += "        if (__builtin_expect(_mSt != CH_DISPATCH_OK, 0)) CH_LEAVE(_mSt); \\\n"
            out += "    } \\\n"
            out += "} while (0)\n"
            out += "#define CH_SRA_MAT_SPILLED(_lm64, _extraRoot) do { \\\n"
            out += "    int32_t _mSt = \(prefix)_sra_mat_all_frame(vm, fp, _curFnId - \(fnId)u, \(nregs)u, _sraSlots, _sraRefs, _sraRegIds, \(numTr)u, (uint64_t)(_lm64), (_extraRoot)); \\\n"
            out += "    cage = vm->cageBase; _curClOff = fp->closure; CH_RELOAD_THIS(); \\\n"
            out += "    if (__builtin_expect(_mSt != CH_DISPATCH_OK, 0)) CH_LEAVE(_mSt); \\\n"
            out += "} while (0)\n"
        } else {
            out += "#define CH_SRA_MAT_ALL(_lm) ((void)0)\n"
            out += "#define CH_SRA_MAT_SPILLED(_lm64, _extraRoot) ((void)0)\n"
        }

        // Self-tail-call elimination (TCO): turn direct self-recursive tail calls (`return f(...)`)
        // into a zero-frame loop jumping back to `L_tco_entry`, while keeping `vm->aotDepth + _tcoDepth < CH_AOT_MAX_DEPTH`
        // so infinite recursion still throws RangeError and debuggers still see every frame.
        var fnUsesThis = false
        var fnUsesNewTarget = false
        var fnUsesSelfClosure = false
        var fnRefsSelfGlobal = false
        for ins in decodedInsts {
            if ins.op == UInt32(CH_OP_LOAD_THIS.rawValue) {
                if ins.b == 3 { fnUsesNewTarget = true }
                else if ins.b == 2 { fnUsesSelfClosure = true }
                else if ins.b == 0 || ins.b == 1 { fnUsesThis = true }
            } else if ins.op == UInt32(CH_OP_GET_GLOBAL.rawValue), !fn.name.isEmpty,
                      Int(ins.extAtom) < module.atoms.count, module.atoms[Int(ins.extAtom)] == fn.name {
                fnRefsSelfGlobal = true
            }
        }
        let canSelfTCO = useFullScalarRegs && unboxedSpec == nil &&
            !fn.isTopLevel && !fn.isClassConstructor && !fn.isDerivedConstructor &&
            fn.generatorKind == 0 && !fn.hasNonSimpleParams && seededChecks.isEmpty &&
            !fnUsesNewTarget && !functionUsesArgumentsOrTry(fn)
        var selfTailCallPcs: [Int: Bool] = [:] // pc -> isProperTailCall (CH_OP_TAIL_CALL)
        if canSelfTCO {
            let firstLbl = labelPcs.min() ?? Int.max
            var entryThisRegs = Set<Int>()
            for ins in decodedInsts where ins.pc < firstLbl {
                if ins.op == UInt32(CH_OP_LOAD_THIS.rawValue) && ins.b <= 1 {
                    entryThisRegs.insert(ins.a)
                }
            }
            for i in 0..<(decodedInsts.count - 1) {
                let ins = decodedInsts[i]
                let nextIns = decodedInsts[i + 1]
                guard nextIns.op == UInt32(CH_OP_RET.rawValue) && nextIns.a == ins.a else { continue }
                switch ins.op {
                case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue),
                     UInt32(CH_OP_TAIL_CALL.rawValue):
                    let cands = callCandidatesAtPc[ins.pc] ?? []
                    if cands.contains(fnId) || (cands.isEmpty && (fnUsesSelfClosure || fnRefsSelfGlobal)) {
                        selfTailCallPcs[ins.pc] = (ins.op == UInt32(CH_OP_TAIL_CALL.rawValue))
                    }
                case UInt32(CH_OP_CALL_METHOD.rawValue):
                    // Only emit self-TCO on CALL_METHOD when arity matches AND the target is either
                    // uniquely this function or invoked on `this` (avoiding bogus TCO loops on
                    // polymorphic delegating methods such as `TCB.run -> this.task.run(packet)`).
                    // A tail call of strict code (`methodPc`) must not use stack at any arity.
                    let cands = callCandidatesAtPc[ins.pc] ?? []
                    let isProper = ins.methodPc != nil
                    if (isProper || ins.c == Int(fn.numParams)) &&
                       (cands == [fnId] || (cands.contains(fnId) && entryThisRegs.contains(ins.b))) {
                        selfTailCallPcs[ins.pc] = isProper
                    }
                default:
                    break
                }
            }
        }
        let hasSelfTCO = !selfTailCallPcs.isEmpty
        let hasBoundedSelfTCO = selfTailCallPcs.values.contains(false)
        if hasBoundedSelfTCO {
            out += "    uint32_t _tcoDepth = 0u; (void)_tcoDepth;\n"
        }

        // Per-basic-block constant tag, primitive SmallValue, and string tracking.
        enum ConstTagKind { case nullish, bool }
        enum KnownPrimSV { case constLit(String); case boolReg }
        var knownConstTag: [Int: ConstTagKind] = [:]
        var knownPrimSV: [Int: KnownPrimSV] = [:]
        var knownStrings: Set<Int> = []

        if hasSelfTCO {
            out += "L_tco_entry:\n"
        }

        // Emit each instruction
        var sraAtLabel: [Int: Set<Int>] = [:]
        var pc = 0
        while pc < fn.code.count {
            let liveHere: RegSet = if let lv = liveness, let idx = pcToInstIdx[pc] { lv.liveIn[idx] } else { allRegsMask }
            let sraLive = "\(liveHere.w0)ULL"
            if labelPcs.contains(pc) {
                if let sp = sraPlan, sp.loopHeaderPcs.contains(pc) {
                    out += "    CH_SRA_MAT_ALL(\(sraLive));\n"
                    mayBeSra.removeAll(keepingCapacity: true)
                } else if sraPlan != nil {
                    if let incoming = sraAtLabel[pc] {
                        mayBeSra.formUnion(incoming)
                    }
                }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                out += "L_pc_\(pc):\n"
                writtenLabels.insert(pc)
                if hasPropCache && backJumpTargetPcs.contains(pc) {
                    // `_propValidMask` is dynamically invalidated on every register def, aliasing
                    // `SET_PROP`, non-pure call, mutating op, and GC safepoint, so property-key
                    // bits remain sound across back-edges (e.g. `this.currentTcb` in a scheduler loop).
                    if !propSlotByPath.isEmpty {
                        let keyMask: UInt32 = propSlotByKey.count >= 32 ? UInt32.max : ((UInt32(1) << UInt32(propSlotByKey.count)) - 1)
                        out += "    _propValidMask &= \(keyMask)u;\n"
                    }
                    mayBeCached = Set(propSlotByKey.values)
                }
            }
            if let gridStencil = gridStencils[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                GridStencilOpt.emitFastStencil(gridStencil, into: &out)
            }
            if let loop = specializedLoops[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                LoopOpt.emitSpecializedLoop(loop, curFnId: fnId, prefix: prefix, fnConsts: fn.consts, into: &out)
            } else if let aloop = allocLoops[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                AllocLoopOpt.emitFastLoop(
                    aloop,
                    curFnId: fnId,
                    linked: closureTargets.isLinked,
                    nregs: nregs,
                    liveAfter: liveness.flatMap { lv in pcToInstIdx[aloop.afterPc].map { lv.liveIn[$0] } } ?? allRegsMask,
                    liveAtStart: liveHere,
                    prefix: prefix,
                    into: &out
                )
            } else if let arrLoop = arrayLoops[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                ArrayLoopOpt.emitFastLoop(arrLoop, consts: fn.consts, into: &out)
            } else if let objLoop = objLoops[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                ObjLoopOpt.emitFastLoop(objLoop, consts: fn.consts, into: &out)
            } else if let ptrLoop = ptrLoops[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                PtrLoopOpt.emitFastLoop(ptrLoop, consts: fn.consts, into: &out)
            } else if let tree = trees.first(where: { $0.startPc == pc }) {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                tree.emitCall(prefix: prefix, registerCount: nregs, isRegisterEntry: isRegEntry,
                              clearCaches: "CH_CLEAR_OBJ_CACHES();" + (hasPropCache ? " _propValidMask = 0u;" : ""), into: &out)
                calledTrees.insert(pc)
            }
            if let saSite = sunkArgSites[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                CallSpecOpt.emitCallSite(saSite, callees: sunkArgCallees, curFnId: fnId, prefix: prefix, into: &out)
            }
            if let fused = fusedLiterals[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitFusedLiteral(fused, curFnId: fnId, linked: closureTargets.isLinked, into: &out)
            }
            if let scs = sunkCallSites[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitSunkCallSite(scs, curFnId: fnId, nregs: nregs, scalarRegs: scalarRegs, liveIn: liveHere, prefix: prefix, inlineLeaves: inlineLeaves, sunkLoops: sunkLoops, into: &out)
            }
            if let sw = intSwitchChains[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitIntSwitchChain(sw, into: &out)
                pc = sw.endPc
                continue
            }
            if let ssw = stringSwitchChains[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitStringSwitchChain(ssw, into: &out)
                pc = ssw.endPc
                continue
            }
            if let ieSw = intIfElseChains[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitIntIfElseChain(ieSw, into: &out)
            }
            if let seSw = strIfElseChains[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitStrIfElseChain(seSw, into: &out)
            }
            if let svSpans = svSpansByStartPc[pc] {
                for sp in svSpans {
                    if mayBeSra.contains(sp.objReg) {
                        out += "    if (__builtin_expect(_sraRef_\(sp.objReg) != 0u, 0)) { CH_SRA_MAT_SLOT(\(sraLive), _sraRef_\(sp.objReg) - 1u, \(sp.objReg)u); }\n"
                    }
                    let entriesStr = sp.verifyEntries.map { entry -> String in
                        let packed = (UInt64(entry.atom) << 32) | (UInt64(entry.icIdx) << 16) | (entry.isWrite ? UInt64(0x8000) : UInt64(0)) | UInt64(entry.slot & 0x7fff)
                        return "\(packed)ULL"
                    }.joined(separator: ", ")
                    let badFlags = sp.hasWrites
                        ? "(CH_FLAG_FROZEN | CH_FLAG_ARGUMENTS | CH_FLAG_PROTO_HOLDER)"
                        : "CH_FLAG_ARGUMENTS"
                    out += "    { static const uint64_t _svS[] = { \(entriesStr) };\n"
                    out += "      ch_aot_shape_view_check(vm, fm, cage, ics, vm->picEpoch, (_curFnId << 8) | \(sp.groupId)u, r\(sp.objReg), \(badFlags), _svS, \(sp.verifyEntries.count)u, &_svOff_\(sp.groupId), &_svFl_\(sp.groupId)); }\n"
                }
            }
            if let fis = fusedIterSteps[pc] {
                if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                knownConstTag.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitFusedIterStep(fis, loop: forOfLoops.byStepPc[pc], into: &out)
            }
            if let sp = skippedPrologueArgs, sp.pc == pc {
                // Defer `arguments` materialization when fp->argc == 0 or fp->argPtr lies strictly
                // below our own fregs[] inside vm->regStack (where GC.c ch_gc_evacuate_frames
                // unconditionally traces and relocates caller fregs and extra-arg gaps in place).
                // Otherwise materialize eagerly before subsequent spills or GC can invalidate argPtr.
                out += "    r\(sp.origReg) = CH_ETAG_EMPTY;\n"
                out += "    if (__builtin_expect(fp->argc > 0 && !(fp->argPtr >= vm->regStack && fp->argPtr < fregs), 0)) {\n"
                out += "        vm->fp = fp;\n"
                out += "        uint64_t _ao = CH_ETAG_UNDEFINED;\n"
                out += "        int32_t _stA0 = ch_slow_new_arguments(vm, fp, 0xffffu, &_ao);\n"
                // The allocation can move the closure, `this`, and the arguments.
                out += "        cage = vm->cageBase;\n"
                out += "        _curClOff = fp->closure;\n"
                out += "        CH_RELOAD_THIS();\n"
                for p in 0..<Int(fn.numParams) where scalarRegs.contains(p) {
                    out += "        r\(p) = fregs[\(p)];\n"
                }
                emitCheckStatus("_stA0")
                out += "        r\(sp.origReg) = _ao;\n"
                out += "    }\n"
                pc += 1
                continue
            }
            if let fa = fusedApplyAtPc[pc], let lv = liveness {
                let cIns = decodedInsts[fa.callInstIdx]
                var spillBefore = lv.liveIn[fa.startInstIdx]
                spillBefore.remove(fa.argsReg)
                let spillCall = lv.liveIn[fa.callInstIdx]
                let reloadAfter = catchPcs.isEmpty ? lv.liveOut[fa.callInstIdx].subtracting(lv.defs[fa.callInstIdx]) : lv.liveOut[fa.callInstIdx]
                var initLeafCands: [InlineCtorLeafSpec] = []
                if let pName = applyTargetPropAtPc[cIns.pc],
                   let wideCands = calleeHints.widePropCandidates[pName] {
                    for cid in wideCands {
                        if let ctorSpec = ctorLeavesById[cid] {
                            initLeafCands.append(ctorSpec)
                            usedInitLeafIds.insert(cid)
                        }
                    }
                }
                if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                emitFusedApplyArguments(
                    origArgsReg: fa.origArgsReg,
                    argsReg: fa.argsReg,
                    dst: cIns.a,
                    fnReg: cIns.b,
                    thisArgReg: cIns.b + 1,
                    applyAtom: cIns.extAtom,
                    applyIc: cIns.extIC,
                    callPc: cIns.pc,
                    nregs: nregs,
                    scalarRegs: scalarRegs,
                    spillBefore: spillBefore,
                    spillCall: spillCall,
                    reloadAfter: reloadAfter,
                    curFnId: fnId,
                    prefix: prefix,
                    regEntryMask: regEntryMask,
                    initLeafCandidates: initLeafCands,
                    into: &out
                )
                pc = cIns.pc + cIns.len
                continue
            }
            // Not the words in `fn.code`: the decoder changes tail calls of methods.
            guard let instIdx = pcToInstIdx[pc] else {
                pc += 1
                continue
            }
            let inst = decodedInsts[instIdx]
            let op = inst.op
            let a = inst.a
            let b = inst.b
            let c = inst.c
            let bx = inst.bx
            let sbx = inst.sbx

            let kn = knownNums[instIdx]
            let spillMask: RegSet
            let reloadEndMask: RegSet
            let reloadMidMask: RegSet
            let liveOutMask: RegSet
            if let lv = liveness {
                let idx = instIdx
                spillMask = lv.liveIn[idx]
                reloadMidMask = lv.liveIn[idx]
                // A direct call also spills these registers. A register that is not live before the call
                // can hold a pointer from before a GC, so it must not go into the frame.
                // @ref LLP 0002#c-rooting-and-initialization -- a dead register in the frame is a stale GC root
                reloadEndMask = catchPcs.isEmpty ? lv.liveOut[idx].subtracting(lv.defs[idx]) : lv.liveOut[idx].intersection(lv.liveIn[idx])
                liveOutMask = lv.liveOut[idx]
            } else {
                spillMask = allRegsMask
                reloadMidMask = allRegsMask
                reloadEndMask = allRegsMask
                liveOutMask = allRegsMask
            }

            // Materialize any SRA-tracked source register read by a non-SRA-aware instruction,
            // propagate `mayBeSra` along forward branches, and materialize all active SRA slots
            // before any back-edge jump into a loop header.
            if let sp = sraPlan, let lv = liveness {
                let idx = instIdx
                if op == UInt32(CH_OP_JMP.rawValue) || op == UInt32(CH_OP_JMP_FALSE.rawValue) || op == UInt32(CH_OP_JMP_TRUE.rawValue) {
                    let tgt = pc + 1 + sbx
                    if sp.loopHeaderPcs.contains(tgt) {
                        if !mayBeSra.isEmpty {
                            out += "    CH_SRA_MAT_ALL(\(sraLive));\n"
                            if op == UInt32(CH_OP_JMP.rawValue) { mayBeSra.removeAll(keepingCapacity: true) }
                        }
                    } else {
                        if (op == UInt32(CH_OP_JMP_FALSE.rawValue) || op == UInt32(CH_OP_JMP_TRUE.rawValue)) && mayBeSra.contains(a) {
                            out += "    if (__builtin_expect(_sraRef_\(a) != 0u, 0)) { CH_SRA_MAT_SLOT(\(sraLive), _sraRef_\(a) - 1u, \(a)u); }\n"
                            mayBeSra.remove(a)
                        }
                        if !mayBeSra.isEmpty {
                            sraAtLabel[tgt, default: []].formUnion(mayBeSra)
                        }
                        if op == UInt32(CH_OP_JMP.rawValue) {
                            mayBeSra.removeAll(keepingCapacity: true)
                        }
                    }
                } else if op == UInt32(CH_OP_SWITCH_INT.rawValue) || op == UInt32(CH_OP_SWITCH_STR.rawValue) {
                    if !mayBeSra.isEmpty {
                        out += "    CH_SRA_MAT_ALL(\(sraLive));\n"
                        mayBeSra.removeAll(keepingCapacity: true)
                    }
                } else if !mayBeSra.isEmpty {
                    var sraHandledUses = RegSet()
                    if op == UInt32(CH_OP_MOVE.rawValue) {
                        if sp.trackedRegSet.contains(a) && mayBeSra.contains(b) {
                            sraHandledUses.insert(b)
                        }
                    } else if op == UInt32(CH_OP_GET_PROP.rawValue) {
                        if mayBeSra.contains(b) {
                            sraHandledUses.insert(b)
                        }
                    } else if op == UInt32(CH_OP_CALL_METHOD.rawValue) || op == UInt32(CH_OP_CALL.rawValue) ||
                              op == UInt32(CH_OP_CALL_THIS.rawValue) || op == UInt32(CH_OP_TAIL_CALL.rawValue) {
                        let isCallThis = (op == UInt32(CH_OP_CALL_THIS.rawValue) || op == UInt32(CH_OP_TAIL_CALL.rawValue))
                        let isMethod = (op == UInt32(CH_OP_CALL_METHOD.rawValue))
                        let argBase = isCallThis ? (b + 2) : (b + 1)
                        let cands = callCandidatesAtPc[pc] ?? []
                        var anyAcceptsThis = false
                        var acceptedArgs = Set<Int>()
                        for cid in cands {
                            if let sraSpec = sraModule.leavesById[cid], sraSpec.base.numParams == c {
                                if sraSpec.canAcceptSraThis && (isMethod || isCallThis) {
                                    anyAcceptsThis = true
                                }
                                for p in 0..<c where sraSpec.inputLayouts[p] != nil {
                                    acceptedArgs.insert(p)
                                }
                            }
                        }
                        if anyAcceptsThis {
                            let thisR = isMethod ? b : (b + 1)
                            if mayBeSra.contains(thisR) { sraHandledUses.insert(thisR) }
                        }
                        for p in acceptedArgs {
                            let ar = argBase + p
                            if mayBeSra.contains(ar) { sraHandledUses.insert(ar) }
                        }
                    }
                    for tr in sp.trackedRegs where mayBeSra.contains(tr) && lv.uses[idx].contains(tr) && !sraHandledUses.contains(tr) {
                        out += "    if (__builtin_expect(_sraRef_\(tr) != 0u, 0)) { CH_SRA_MAT_SLOT(\(sraLive), _sraRef_\(tr) - 1u, \(tr)u); }\n"
                        mayBeSra.remove(tr)
                    }
                }
            }

            switch op {
            case UInt32(CH_OP_NOP.rawValue):
                pc += inst.len - 1

            case UInt32(CH_OP_LOAD_CONST.rawValue):
                out += "    r\(a) = ch_f64_to_u64(consts[\(bx)]);\n"

            case UInt32(CH_OP_LOAD_INT.rawValue):
                out += "    r\(a) = ch_f64_to_u64_nonan((double)\(sbx));\n"

            case UInt32(CH_OP_LOAD_IMM.rawValue):
                let tag: String = switch b {
                case 1: "CH_ETAG_NULL"
                case 2: "CH_ETAG_FALSE"
                case 3: "CH_ETAG_TRUE"
                case 4: "CH_ETAG_EMPTY"
                default: "CH_ETAG_UNDEFINED"
                }
                out += "    r\(a) = \(tag);\n"

            case UInt32(CH_OP_LOAD_STR.rawValue):
                // Each loaded module has a table of strings, and the verifier checks the index.
                out += "    if (__builtin_expect(fm->strPool[\(bx)] != 0u, 1)) {\n"
                out += "        r\(a) = fm->strPool[\(bx)];\n"
                out += "    } else {\n"
                emitSpillMask(spillMask)
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        int32_t _st = ch_slow_load_str(vm, \(bx)u, &_out);\n"
                emitReloadMask(reloadEndMask)
                emitCheckStatus("_st")
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_MOVE.rawValue):
                if a != b {
                    out += "    r\(a) = r\(b);\n"
                    if let sp = sraPlan, sp.trackedRegSet.contains(a) {
                        if mayBeSra.contains(b) {
                            out += "    _sraRef_\(a) = _sraRef_\(b);\n"
                            mayBeSra.insert(a)
                        } else {
                            if mayBeSra.contains(a) {
                                out += "    _sraRef_\(a) = 0u;\n"
                                mayBeSra.remove(a)
                            }
                        }
                    }
                }

            case UInt32(CH_OP_ADD.rawValue):
                if kn.contains(b) && kn.contains(c) {
                    out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
                } else if knownStrings.contains(b) || knownStrings.contains(c) {
                    out += "    {\n"
                    if let lv = liveness,
                       let curIdx = pcToInstIdx[pc], curIdx + 1 < decodedInsts.count {
                        let ins1 = decodedInsts[curIdx + 1]
                        if !labelPcs.contains(ins1.pc) {
                            if ins1.op == UInt32(CH_OP_LOAD_STR.rawValue), curIdx + 2 < decodedInsts.count {
                                let ins2 = decodedInsts[curIdx + 2]
                                let sreg = ins1.a
                                let strIdx = ins1.bx
                                let isLeft = (ins2.op == UInt32(CH_OP_ADD.rawValue) && ins2.b == a && ins2.c == sreg)
                                let isRight = (ins2.op == UInt32(CH_OP_ADD.rawValue) && ins2.b == sreg && ins2.c == a)
                                if (isLeft || isRight) && !labelPcs.contains(ins2.pc) && sreg != a &&
                                   (ins2.a == a || !lv.liveOut[curIdx + 2].contains(a)) {
                                    let str3Lbl = "L_str3_done_\(pc)"
                                    out += "        if (__builtin_expect(fm->strPool[\(strIdx)] != 0u, 1)) {\n"
                                    out += "            uint64_t _s3c = fm->strPool[\(strIdx)];\n"
                                    out += "            uint64_t _s3out = CH_ETAG_UNDEFINED;\n"
                                    let args3 = isLeft ? "r\(b), r\(c), _s3c" : "_s3c, r\(b), r\(c)"
                                    out += "            if (__builtin_expect(ch_concat_str3_fast(vm, \(args3), &_s3out), 1)) {\n"
                                    out += "                r\(sreg) = _s3c;\n"
                                    out += "                r\(ins2.a) = _s3out;\n"
                                    out += "                goto \(str3Lbl);\n"
                                    out += "            }\n"
                                    out += "        }\n"
                                    str3DoneAtPc[ins2.pc] = str3Lbl
                                }
                            } else if ins1.op == UInt32(CH_OP_ADD.rawValue),
                                      (ins1.a == a || !lv.liveOut[curIdx + 1].contains(a)) {
                                let isLeft = (ins1.b == a && ins1.c != a)
                                let isRight = (ins1.c == a && ins1.b != a)
                                if isLeft || isRight {
                                    let str3Lbl = "L_str3_done_\(pc)"
                                    out += "        {\n"
                                    out += "            uint64_t _s3out = CH_ETAG_UNDEFINED;\n"
                                    let args3 = isLeft ? "r\(b), r\(c), r\(ins1.c)" : "r\(ins1.b), r\(b), r\(c)"
                                    out += "            if (__builtin_expect(ch_concat_str3_fast(vm, \(args3), &_s3out), 1)) {\n"
                                    out += "                r\(ins1.a) = _s3out;\n"
                                    out += "                goto \(str3Lbl);\n"
                                    out += "            }\n"
                                    out += "        }\n"
                                    str3DoneAtPc[ins1.pc] = str3Lbl
                                }
                            }
                        }
                    }
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        if (__builtin_expect(!ch_concat_str_fast(vm, r\(b), r\(c), &_out), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_add(vm, r\(b), r\(c), &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                } else {
                    let numCond = (b == c || kn.contains(c)) ? "ch_is_number(r\(b))" : (kn.contains(b) ? "ch_is_number(r\(c))" : "ch_is_number(r\(b)) && ch_is_number(r\(c))")
                    out += "    if (__builtin_expect(\(numCond), 1)) {\n"
                    out += "        r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
                    out += "    } else {\n"
                    // Detect 3-operand ASCII string concat chains (`(a + b) + c` or `c + (a + b)`,
                    // with an optional intervening `LOAD_STR`) on the non-numeric path so dead
                    // intermediate strings are never allocated, with zero cost to numeric adds.
                    if let lv = liveness,
                       let curIdx = pcToInstIdx[pc], curIdx + 1 < decodedInsts.count {
                        let ins1 = decodedInsts[curIdx + 1]
                        if !labelPcs.contains(ins1.pc) {
                            if ins1.op == UInt32(CH_OP_LOAD_STR.rawValue), curIdx + 2 < decodedInsts.count {
                                let ins2 = decodedInsts[curIdx + 2]
                                let sreg = ins1.a
                                let strIdx = ins1.bx
                                let isLeft = (ins2.op == UInt32(CH_OP_ADD.rawValue) && ins2.b == a && ins2.c == sreg)
                                let isRight = (ins2.op == UInt32(CH_OP_ADD.rawValue) && ins2.b == sreg && ins2.c == a)
                                if (isLeft || isRight) && !labelPcs.contains(ins2.pc) && sreg != a &&
                                   (ins2.a == a || !lv.liveOut[curIdx + 2].contains(a)) {
                                    let str3Lbl = "L_str3_done_\(pc)"
                                    out += "        if (__builtin_expect(fm->strPool[\(strIdx)] != 0u, 1)) {\n"
                                    out += "            uint64_t _s3c = fm->strPool[\(strIdx)];\n"
                                    out += "            uint64_t _s3out = CH_ETAG_UNDEFINED;\n"
                                    let args3 = isLeft ? "r\(b), r\(c), _s3c" : "_s3c, r\(b), r\(c)"
                                    out += "            if (__builtin_expect(ch_concat_str3_fast(vm, \(args3), &_s3out), 1)) {\n"
                                    out += "                r\(sreg) = _s3c;\n"
                                    out += "                r\(ins2.a) = _s3out;\n"
                                    out += "                goto \(str3Lbl);\n"
                                    out += "            }\n"
                                    out += "        }\n"
                                    str3DoneAtPc[ins2.pc] = str3Lbl
                                }
                            } else if ins1.op == UInt32(CH_OP_ADD.rawValue),
                                      (ins1.a == a || !lv.liveOut[curIdx + 1].contains(a)) {
                                let isLeft = (ins1.b == a && ins1.c != a)
                                let isRight = (ins1.c == a && ins1.b != a)
                                if isLeft || isRight {
                                    let str3Lbl = "L_str3_done_\(pc)"
                                    out += "        {\n"
                                    out += "            uint64_t _s3out = CH_ETAG_UNDEFINED;\n"
                                    let args3 = isLeft ? "r\(b), r\(c), r\(ins1.c)" : "r\(ins1.b), r\(b), r\(c)"
                                    out += "            if (ch_concat_str3_fast(vm, \(args3), &_s3out)) {\n"
                                    out += "                r\(ins1.a) = _s3out;\n"
                                    out += "                goto \(str3Lbl);\n"
                                    out += "            }\n"
                                    out += "        }\n"
                                    str3DoneAtPc[ins1.pc] = str3Lbl
                                }
                            }
                        }
                    }
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        double _pl = 0.0, _pr = 0.0;\n"
                    out += "        if (ch_concat_str_fast(vm, r\(b), r\(c), &_out)) {\n"
                    out += "        } else if (ch_try_prim_to_number(r\(b), &_pl) && ch_try_prim_to_number(r\(c), &_pr)) {\n"
                    out += "            _out = ch_f64_to_u64(_pl + _pr);\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_add(vm, r\(b), r\(c), &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                }
                if let str3Lbl = str3DoneAtPc[pc] {
                    out += "    \(str3Lbl): ;\n"
                }

            case UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue):
                let exprFast: String
                let exprSlow: String
                let isMod = op == UInt32(CH_OP_MOD.rawValue)
                switch op {
                case UInt32(CH_OP_SUB.rawValue):
                    exprFast = "ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c))"
                    exprSlow = "_l - _r"
                case UInt32(CH_OP_MUL.rawValue):
                    exprFast = "ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c))"
                    exprSlow = "_l * _r"
                case UInt32(CH_OP_DIV.rawValue):
                    exprFast = "ch_u64_to_f64(r\(b)) / ch_u64_to_f64(r\(c))"
                    exprSlow = "_l / _r"
                default:
                    exprFast = "fmod(ch_u64_to_f64(r\(b)), ch_u64_to_f64(r\(c)))"
                    exprSlow = "fmod(_l, _r)"
                }
                let fastStmt = isMod
                    ? "ch_aot_mod_num(r\(b), r\(c))"
                    : "ch_box_arith_result(\(exprFast))"
                if kn.contains(b) && kn.contains(c) {
                    out += "    r\(a) = \(fastStmt);\n"
                } else {
                    let numCond = (b == c || kn.contains(c)) ? "ch_is_number(r\(b))" : (kn.contains(b) ? "ch_is_number(r\(c))" : "ch_is_number(r\(b)) && ch_is_number(r\(c))")
                    let biCond = (b == c || kn.contains(c)) ? "ch_may_be_bigint(r\(b))" : (kn.contains(b) ? "ch_may_be_bigint(r\(c))" : "ch_may_be_bigint(r\(b)) || ch_may_be_bigint(r\(c))")
                    out += "    if (__builtin_expect(\(numCond), 1)) {\n"
                    out += "        r\(a) = \(fastStmt);\n"
                    out += "    } else {\n"
                    out += "        double _l = 0.0, _r = 0.0;\n"
                    out += "        if (__builtin_expect(ch_try_prim_to_number(r\(b), &_l) && ch_try_prim_to_number(r\(c), &_r), 1)) {\n"
                    out += "            r\(a) = ch_f64_to_u64(\(exprSlow));\n"
                    out += "        } else if (__builtin_expect(\(biCond), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_binary_op(vm, \(op)u, r\(b), r\(c), &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = _out;\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_to_number(vm, r\(b), &_l);\n"
                    out += "            if (__builtin_expect(_st == CH_DISPATCH_OK, 1)) _st = ch_slow_to_number(vm, fregs[\(c)], &_r);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = ch_f64_to_u64(\(exprSlow));\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_NEG.rawValue):
                if kn.contains(b) {
                    out += "    r\(a) = ch_f64_to_u64(-ch_u64_to_f64(r\(b)));\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_number(r\(b)), 1)) {\n"
                    out += "        r\(a) = ch_f64_to_u64(-ch_u64_to_f64(r\(b)));\n"
                    out += "    } else {\n"
                    out += "        double _l = 0.0;\n"
                    out += "        if (__builtin_expect(ch_try_prim_to_number(r\(b), &_l), 1)) {\n"
                    out += "            r\(a) = ch_f64_to_u64(-_l);\n"
                    out += "        } else if (__builtin_expect(ch_may_be_bigint(r\(b)), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_binary_op(vm, \(op)u, r\(b), CH_ETAG_UNDEFINED, &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = _out;\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_to_number(vm, r\(b), &_l);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = ch_f64_to_u64(-_l);\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_NOT.rawValue):
                if kn.contains(b) {
                    out += "    { double _d = ch_u64_to_f64(r\(b)); r\(a) = (_d != 0.0 && !isnan(_d)) ? CH_ETAG_FALSE : CH_ETAG_TRUE; }\n"
                } else {
                    out += "    r\(a) = ch_aot_truthy_cage(cage, r\(b)) ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
                }

            case UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue), UInt32(CH_OP_BIT_XOR.rawValue),
                 UInt32(CH_OP_SHL.rawValue), UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue):
                let bitExpr: String
                switch op {
                case UInt32(CH_OP_BIT_AND.rawValue):
                    bitExpr = "(double)(ch_f64_to_i32(_l) & ch_f64_to_i32(_r))"
                case UInt32(CH_OP_BIT_OR.rawValue):
                    bitExpr = "(double)(ch_f64_to_i32(_l) | ch_f64_to_i32(_r))"
                case UInt32(CH_OP_BIT_XOR.rawValue):
                    bitExpr = "(double)(ch_f64_to_i32(_l) ^ ch_f64_to_i32(_r))"
                case UInt32(CH_OP_SHL.rawValue):
                    bitExpr = "(double)(int32_t)((uint32_t)ch_f64_to_i32(_l) << (ch_f64_to_u32(_r) & 31u))"
                case UInt32(CH_OP_SHR.rawValue):
                    bitExpr = "(double)(ch_f64_to_i32(_l) >> (ch_f64_to_u32(_r) & 31u))"
                default:
                    bitExpr = "(double)(ch_f64_to_u32(_l) >> (ch_f64_to_u32(_r) & 31u))"
                }
                if kn.contains(b) && kn.contains(c) {
                    out += "    { double _l = ch_u64_to_f64(r\(b)), _r = ch_u64_to_f64(r\(c)); r\(a) = ch_f64_to_u64_nonan(\(bitExpr)); }\n"
                } else {
                    let numCond = (b == c || kn.contains(c)) ? "ch_is_number(r\(b))" : (kn.contains(b) ? "ch_is_number(r\(c))" : "ch_is_number(r\(b)) && ch_is_number(r\(c))")
                    let biCond = (b == c || kn.contains(c)) ? "ch_may_be_bigint(r\(b))" : (kn.contains(b) ? "ch_may_be_bigint(r\(c))" : "ch_may_be_bigint(r\(b)) || ch_may_be_bigint(r\(c))")
                    out += "    if (__builtin_expect(\(numCond), 1)) {\n"
                    out += "        double _l = ch_u64_to_f64(r\(b)), _r = ch_u64_to_f64(r\(c));\n"
                    out += "        r\(a) = ch_f64_to_u64_nonan(\(bitExpr));\n"
                    out += "    } else {\n"
                    out += "        double _l = 0.0, _r = 0.0;\n"
                    out += "        if (__builtin_expect(ch_try_prim_to_number(r\(b), &_l) && ch_try_prim_to_number(r\(c), &_r), 1)) {\n"
                    out += "            r\(a) = ch_f64_to_u64_nonan(\(bitExpr));\n"
                    out += "        } else if (__builtin_expect(\(biCond), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_binary_op(vm, \(op)u, r\(b), r\(c), &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = _out;\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_to_number(vm, r\(b), &_l);\n"
                    out += "            if (__builtin_expect(_st == CH_DISPATCH_OK, 1)) _st = ch_slow_to_number(vm, fregs[\(c)], &_r);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = ch_f64_to_u64_nonan(\(bitExpr));\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue):
                let isLe = op == UInt32(CH_OP_LE.rawValue)
                let cmpOp = isLe ? "<=" : "<"
                if kn.contains(b) && kn.contains(c) {
                    out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(cmpOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                } else {
                    let slowCall = isLe ? "ch_slow_compare_le(vm, r\(b), r\(c))" : "ch_slow_compare_lt(vm, r\(b), r\(c))"
                    let numCond = kn.contains(b) ? "ch_is_number(r\(c))" : (kn.contains(c) ? "ch_is_number(r\(b))" : "ch_is_number(r\(b)) && ch_is_number(r\(c))")
                    out += "    if (__builtin_expect(\(numCond), 1)) {\n"
                    out += "        r\(a) = (ch_u64_to_f64(r\(b)) \(cmpOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                    out += "    } else {\n"
                    emitSpillMask(spillMask)
                    out += "        int32_t _cr = \(slowCall);\n"
                    emitReloadMask(reloadEndMask)
                    out += "        if (__builtin_expect(_cr < 0, 0)) { goto L_unwind_throw; }\n"
                    out += "        r\(a) = _cr ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue):
                let isGe = op == UInt32(CH_OP_GE.rawValue)
                let cmpOp = isGe ? ">=" : ">"
                if kn.contains(b) && kn.contains(c) {
                    out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(cmpOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                } else {
                    let numCond = (b == c || kn.contains(c)) ? "ch_is_number(r\(b))" : (kn.contains(b) ? "ch_is_number(r\(c))" : "ch_is_number(r\(b)) && ch_is_number(r\(c))")
                    out += "    if (__builtin_expect(\(numCond), 1)) {\n"
                    out += "        r\(a) = (ch_u64_to_f64(r\(b)) \(cmpOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                    out += "    } else {\n"
                    emitSpillMask(spillMask)
                    out += "        uint64_t _out = CH_ETAG_FALSE;\n"
                    out += "        int32_t _st = ch_slow_binary_op(vm, \(op)u, r\(b), r\(c), &_out);\n"
                    emitReloadMask(reloadEndMask)
                    emitCheckStatus("_st")
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue):
                let inv = op == UInt32(CH_OP_NEQ.rawValue)
                let fastOp = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                if knownConstTag[b] == .nullish {
                    out += "    r\(a) = (r\(c) == CH_ETAG_NULL || r\(c) == CH_ETAG_UNDEFINED) ? \(tVal) : \(fVal);\n"
                } else if knownConstTag[c] == .nullish {
                    out += "    r\(a) = (r\(b) == CH_ETAG_NULL || r\(b) == CH_ETAG_UNDEFINED) ? \(tVal) : \(fVal);\n"
                } else if kn.contains(b) && kn.contains(c) {
                    out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(fastOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_number(r\(b)) && ch_is_number(r\(c)), 1)) {\n"
                    out += "        r\(a) = (ch_u64_to_f64(r\(b)) \(fastOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                    out += "    } else {\n"
                    out += "        int _eq = ch_loose_eq_fast(cage, r\(b), r\(c));\n"
                    out += "        if (__builtin_expect(_eq >= 0, 1)) {\n"
                    out += "            r\(a) = _eq ? \(tVal) : \(fVal);\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _cr = ch_slow_abstract_eq(vm, r\(b), r\(c));\n"
                    emitReloadMask(reloadEndMask, "            ")
                    out += "            if (__builtin_expect(_cr < 0, 0)) { goto L_unwind_throw; }\n"
                    out += "            r\(a) = _cr ? \(tVal) : \(fVal);\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue):
                let inv = op == UInt32(CH_OP_STRICT_NEQ.rawValue)
                let fastOp = inv ? "!=" : "=="
                let tVal = inv ? "CH_ETAG_FALSE" : "CH_ETAG_TRUE"
                let fVal = inv ? "CH_ETAG_TRUE" : "CH_ETAG_FALSE"
                if knownConstTag[b] != nil || knownConstTag[c] != nil {
                    out += "    r\(a) = (r\(b) == r\(c)) ? \(tVal) : \(fVal);\n"
                } else if kn.contains(b) && kn.contains(c) {
                    out += "    r\(a) = (ch_u64_to_f64(r\(b)) \(fastOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                } else if kn.contains(b) {
                    out += "    r\(a) = (ch_is_number(r\(c)) && ch_u64_to_f64(r\(b)) == ch_u64_to_f64(r\(c))) ? \(tVal) : \(fVal);\n"
                } else if kn.contains(c) {
                    out += "    r\(a) = (ch_is_number(r\(b)) && ch_u64_to_f64(r\(b)) == ch_u64_to_f64(r\(c))) ? \(tVal) : \(fVal);\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_number(r\(b)) && ch_is_number(r\(c)), 1)) {\n"
                    out += "        r\(a) = (ch_u64_to_f64(r\(b)) \(fastOp) ch_u64_to_f64(r\(c))) ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                    out += "    } else if (r\(b) == r\(c)) {\n"
                    out += "        r\(a) = \(tVal);\n"
                    out += "    } else if (ch_is_string(r\(b)) && ch_is_string(r\(c))) {\n"
                    out += "        r\(a) = ch_str_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal);\n"
                    out += "    } else if (__builtin_expect(ch_is_cell(r\(b)) && ch_is_cell(r\(c)), 0)) {\n"
                    out += "        r\(a) = ch_bigint_eq_fast(cage, r\(b), r\(c)) ? \(tVal) : \(fVal);\n"
                    out += "    } else {\n"
                    out += "        r\(a) = \(fVal);\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_JMP.rawValue):
                let target = pc + 1 + sbx
                if sbx < 0 {
                    out += "    if (__builtin_expect(vm->hasFuelLimit != 0u, 0) && ch_aot_use_fuel(vm)) CH_LEAVE(CH_DISPATCH_BUDGET);\n"
                }
                out += "    goto L_pc_\(target);\n"

            case UInt32(CH_OP_JMP_FALSE.rawValue):
                let target = pc + 1 + sbx
                if knownConstTag[a] == .bool {
                    out += "    if (r\(a) == CH_ETAG_FALSE) {\n"
                } else if kn.contains(a) {
                    out += "    { double _jd = ch_u64_to_f64(r\(a)); if (!(_jd != 0.0 && !isnan(_jd))) {\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_FALSE || (r\(a) != CH_ETAG_TRUE && !ch_aot_truthy_cage(cage, r\(a)))) {\n"
                }
                if sbx < 0 {
                    out += "        if (__builtin_expect(vm->hasFuelLimit != 0u, 0) && ch_aot_use_fuel(vm)) CH_LEAVE(CH_DISPATCH_BUDGET);\n"
                }
                out += "        goto L_pc_\(target);\n"
                out += (knownConstTag[a] != .bool && kn.contains(a)) ? "    } }\n" : "    }\n"

            case UInt32(CH_OP_JMP_TRUE.rawValue):
                let target = pc + 1 + sbx
                if knownConstTag[a] == .bool {
                    out += "    if (r\(a) == CH_ETAG_TRUE) {\n"
                } else if kn.contains(a) {
                    out += "    { double _jd = ch_u64_to_f64(r\(a)); if (_jd != 0.0 && !isnan(_jd)) {\n"
                } else {
                    out += "    if (r\(a) == CH_ETAG_TRUE || (r\(a) != CH_ETAG_FALSE && ch_aot_truthy_cage(cage, r\(a)))) {\n"
                }
                if sbx < 0 {
                    out += "        if (__builtin_expect(vm->hasFuelLimit != 0u, 0) && ch_aot_use_fuel(vm)) CH_LEAVE(CH_DISPATCH_BUDGET);\n"
                }
                out += "        goto L_pc_\(target);\n"
                out += (knownConstTag[a] != .bool && kn.contains(a)) ? "    } }\n" : "    }\n"

            case UInt32(CH_OP_NEW_OBJECT.rawValue):
                out += "    {\n"
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_new_object_fast(vm, \(b)u, &_out), 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            int32_t _st = ch_slow_new_object(vm, \(b)u, &_out);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_NEW_ARRAY.rawValue):
                out += "    {\n"
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_new_array_fast(vm, \(b)u, \(c)u, &_out), 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            int32_t _st = ch_slow_new_array(vm, \(b)u, \(c)u, &_out);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_NEW_OBJ_BUF.rawValue):
                out += "    {\n"
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_new_obj_buf_fast(vm, fm, \(bx)u, &_out), 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            int32_t _st = ch_slow_new_obj_buf(vm, \(bx)u, &_out);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_NEW_ARR_BUF.rawValue):
                out += "    {\n"
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_new_arr_buf_fast(vm, fm, \(bx)u, &_out), 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            int32_t _st = ch_slow_new_arr_buf(vm, \(bx)u, &_out);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_SWITCH_INT.rawValue):
                let range = bx
                let total = 3 + range
                let basePc = pc + total
                let minVal = Int32(bitPattern: fn.code[pc + 1])
                let defRel = Int(Int32(bitPattern: fn.code[pc + 2]))
                let defTarget = basePc + defRel
                out += "    switch (ch_switch_int_slot(r\(a), (int32_t)\(minVal), \(range)u)) {\n"
                for si in 0..<range {
                    let rel = Int(Int32(bitPattern: fn.code[pc + 3 + si]))
                    let t = basePc + rel
                    if t != defTarget {
                        out += "        case \(si)u: goto L_pc_\(t);\n"
                    }
                }
                out += "        default: goto L_pc_\(defTarget);\n"
                out += "    }\n"
                pc += total - 1

            case UInt32(CH_OP_SWITCH_STR.rawValue):
                let log2Sz = bx
                let sz = 1 << log2Sz
                let total = 2 + 2 * sz
                let basePc = pc + total
                let defRel = Int(Int32(bitPattern: fn.code[pc + 1]))
                let defTarget = basePc + defRel
                var swCases: [StringSwitchCase] = []
                for si in 0..<sz {
                    let sIdx = fn.code[pc + 2 + 2 * si]
                    if sIdx != 0xFFFF_FFFF && Int(sIdx) < module.strings.count {
                        let s = module.strings[Int(sIdx)]
                        let bytes = Array(s.utf8)
                        var h: UInt32 = 2166136261
                        for bVal in bytes { h ^= UInt32(bVal); h &*= 16777619 }
                        let rel = Int(Int32(bitPattern: fn.code[pc + 3 + 2 * si]))
                        swCases.append(StringSwitchCase(bytes: bytes, hash: h, targetPc: basePc + rel))
                    }
                }
                let swChain = StringSwitchChain(startPc: pc, endPc: basePc, discReg: a, tmpReg: 0, condReg: 0, cases: swCases)
                emitStringSwitchChain(swChain, into: &out)
                out += "    goto L_pc_\(defTarget);\n"
                pc += total - 1

            case UInt32(CH_OP_GET_PROP.rawValue):
                let propPc = pc
                pc += 1
                let ext = fn.code[pc]
                let atomId = ext & 0xffff
                let icIdx = ext >> 16
                let propAtomName: String? = Int(atomId) < module.atoms.count ? module.atoms[Int(atomId)] : nil
                let siteGetPropFn: String
                let isSlim = !hasFullInlineOps(at: propPc)
                if useCompactOps {
                    siteGetPropFn = "ch_aot_get_prop_mega_ol"
                } else if propAtomName == "prototype" {
                    siteGetPropFn = "ch_aot_get_prop_prototype"
                } else if getPropClosureHintAtPc.contains(propPc) {
                    siteGetPropFn = isSlim ? "ch_aot_get_prop_fn_mega_slim" : "ch_aot_get_prop_fn_mega"
                } else if methodReadPcs.contains(propPc) {
                    // Inline leaves find a method only in a cache entry of the kind that this lookup makes.
                    siteGetPropFn = "ch_aot_get_method_mega"
                } else {
                    siteGetPropFn = isSlim ? "ch_aot_get_prop_mega_slim" : "ch_aot_get_prop_mega"
                }
                // An inline function has no result for a property with a getter.
                func readsGetter(_ leaf: InlineLeafSpec) -> Bool {
                    leaf.insts.contains { ins in
                        ins.op == UInt32(CH_OP_GET_PROP.rawValue) && Int(ins.extAtom) < module.atoms.count
                            && calleeHints.getterCandidates[module.atoms[Int(ins.extAtom)]] != nil
                    }
                }
                // The inline functions of the getters that the property can have.
                // @ref LLP 0004#inline-getters -- which getters, and why their values have a code of their own
                let inlineGetters: [InlineLeafSpec] = useCompactOps || methodReadPcs.contains(propPc) || builtinMethodReadPcs.contains(propPc)
                    ? []
                    : (propAtomName.flatMap { calleeHints.getterCandidates[$0] } ?? []).compactMap { inlineLeavesById[$0] }
                        .filter { $0.numParams == 0 && !$0.mutatesExisting && !readsGetter($0) }
                usedInlineLeafIds.formUnion(inlineGetters.map(\.fnId))
                let siteFirstLookup = builtinMethodReadPcs.contains(propPc)
                    ? "ch_aot_find_builtin_method(vm, cage, vm->picEpoch, r\(b), &ics[\(icIdx)], &_out) ? 1 : "
                    : (inlineGetters.isEmpty ? "" : "ch_aot_find_getter(cage, vm->picEpoch, r\(b), &ics[\(icIdx)], &_out) ? "
                        + (captureKnownObjPcs.contains(propPc) ? "(_koOff_\(b) = 0u, 3)" : "3") + " : ")
                // The part of the site for a lookup that did not return the value of a data property.
                func emitPropMiss(_ indent: String) {
                    out += "\(indent)if (__builtin_expect(_hit != 1, \(inlineGetters.isEmpty ? 0 : 1))) {\n"
                    var inner = indent + "    "
                    if !inlineGetters.isEmpty {
                        out += "\(inner)if (_hit == 3 && ch_is_closure(_out) && vm->debugFlags == 0 && vm->hasFuelLimit == 0) {\n"
                        out += "\(inner)    const uint32_t _gOff = ch_as_ptr(_out);\n"
                        out += "\(inner)    ChCellHeader _gh; memcpy(&_gh, cage + _gOff, sizeof(_gh));\n"
                        out += "\(inner)    const uint32_t _gId = _gh.extra - (_curFnId - \(fnId)u);\n"
                        for (k, getter) in inlineGetters.enumerated() {
                            out += "\(inner)    \(k == 0 ? "if" : "else if") (_gId == \(getter.fnId)u) { if (\(prefix)_inl_\(getter.fnId)(vm, cage, &vm->funcs[_gh.extra], _gOff, r\(b), &_out)) _hit = CH_PROP_HIT_GETTER_VALUE; }\n"
                        }
                        out += "\(inner)}\n"
                    }
                    out += "\(inner)if (_hit != CH_PROP_HIT_GETTER_VALUE) {\n"
                    inner += "    "
                    emitSpillMask(spillMask, inner)
                    out += "\(inner)uint64_t _slowOut = _out;\n"
                    out += "\(inner)int32_t _st = ch_aot_get_prop_slow(vm, fp, _hit, r\(b), \(atomId)u, &ics[\(icIdx)], _accFn, &_slowOut);\n"
                    emitReloadMask(reloadEndMask, inner)
                    emitCheckStatus("_st", indent: inner)
                    out += "\(inner)_out = _slowOut;\n"
                    out += "\(indent)    }\n"
                    out += "\(indent)}\n"
                }
                let propKey = (UInt64(b) << 32) | UInt64(atomId)
                let propSlot = hasPropCache ? propSlotByKey[propKey] : nil
                let pathEntry = (hasPropCache && propSlot == nil) ? propPathAtPc[propPc] : nil
                let dstClearMask: UInt32 = (hasPropCache && a < propMaskByObjReg.count) ? propMaskByObjReg[a] : 0
                let sraGpHandled = mayBeSra.contains(b)
                var sraGpEmittedJump = false
                if sraGpHandled {
                    let matchingFieldLayouts = sraModule.allLayouts.compactMap { lay -> (Int, Int)? in
                        guard let fi = lay.atomToField[atomId] else { return nil }
                        return (lay.layoutId, fi)
                    }
                    out += "    if (__builtin_expect(_sraRef_\(b) != 0u, 1)) {\n"
                    out += "        uint32_t _gs = (uint32_t)_sraRef_\(b) - 1u;\n"
                    if !matchingFieldLayouts.isEmpty {
                        out += "        if (__builtin_expect(_sraSlots[_gs].epoch == vm->picEpoch, 1)) {\n"
                        for (mi, pair) in matchingFieldLayouts.enumerated() {
                            let kw = mi == 0 ? "if" : "else if"
                            out += "            \(kw) (_sraSlots[_gs].layout == \(pair.0)u) {\n"
                            out += "                r\(a) = ch_f64_to_u64(_sraSlots[_gs].f[\(pair.1)]);\n"
                            if dstClearMask != 0 {
                                out += "                _propValidMask &= ~\(dstClearMask)u;\n"
                            }
                            if sraPlan!.trackedRegSet.contains(a) {
                                out += "                _sraRef_\(a) = 0u;\n"
                            }
                            out += "                goto L_sra_gp_done_\(propPc);\n"
                            out += "            }\n"
                        }
                        out += "        }\n"
                        sraGpEmittedJump = true
                    }
                    out += "        CH_SRA_MAT_SLOT(\(sraLive), _gs, \(b)u);\n"
                    out += "    }\n"
                }
                if let slot = propSlot, mayBeCached.contains(slot) {
                    let bit: UInt32 = 1 << UInt32(slot)
                    out += "    if (__builtin_expect((_propValidMask & \(bit)u) != 0u, 1)) {\n"
                    out += "        r\(a) = _pcv_\(slot);\n"
                    if dstClearMask != 0 {
                        out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                    }
                    out += "    } else {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        int _hit = 1;\n"
                    if let svAcc = svAccessAtPc[propPc] {
                        out += "        if (__builtin_expect(_svOff_\(svAcc.groupId) != 0u, 1)) {\n"
                        out += "            uint32_t _sv; memcpy(&_sv, cage + _svOff_\(svAcc.groupId) + sizeof(ChObjectCell) + \(svAcc.slot * 4)u, 4);\n"
                        out += "            _out = ch_aot_unpack_sv(cage, _sv);\n"
                        out += "        } else {\n"
                        out += "            uint32_t _accFn = 0;\n"
                        out += "            _hit = ch_aot_get_prop_mega_ol(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                        emitPropMiss("            ")
                        out += "        }\n"
                    } else {
                        out += "        uint32_t _accFn = 0;\n"
                        out += "        _hit = \(siteFirstLookup)\(siteGetPropFn)(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                        emitPropMiss("        ")
                    }
                    out += "        r\(a) = _out;\n"
                    if dstClearMask != 0 {
                        out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                    }
                    if a != b {
                        out += "        if (__builtin_expect(_hit == 1, 1)) { _pcv_\(slot) = _out; _propValidMask |= \(bit)u; }\n"
                    }
                    out += "    }\n"
                    if a == b {
                        mayBeCached.remove(slot)
                    }
                    if dstClearMask != 0 {
                        for k in 0..<propSlotCount where (dstClearMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                    }
                } else if let pe = pathEntry, let parentSlot = pe.parentSlot {
                    let bit: UInt32 = 1 << UInt32(pe.slot)
                    let pBit: UInt32 = 1 << UInt32(parentSlot)
                    if mayBeCached.contains(pe.slot) {
                        out += "    if (__builtin_expect((_propValidMask & \(bit)u) != 0u, 1)) {\n"
                        out += "        r\(a) = _pcv_\(pe.slot);\n"
                        if dstClearMask != 0 {
                            out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                        }
                        out += "    } else {\n"
                        out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                        out += "        uint32_t _accFn = 0;\n"
                        out += "        int _hit = \(siteFirstLookup)\(siteGetPropFn)(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                        emitPropMiss("        ")
                        out += "        r\(a) = _out;\n"
                        if dstClearMask != 0 {
                            out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                        }
                        out += "        if (__builtin_expect(_hit == 1 && (_propValidMask & \(pBit)u) != 0u, 1)) { _pcv_\(pe.slot) = _out; _propValidMask |= \(bit)u; }\n"
                        out += "    }\n"
                    } else {
                        out += "    {\n"
                        out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                        out += "        uint32_t _accFn = 0;\n"
                        out += "        int _hit = \(siteFirstLookup)\(siteGetPropFn)(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                        emitPropMiss("        ")
                        out += "        r\(a) = _out;\n"
                        if dstClearMask != 0 {
                            out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                        }
                        out += "        if (__builtin_expect(_hit == 1 && (_propValidMask & \(pBit)u) != 0u, 1)) { _pcv_\(pe.slot) = _out; _propValidMask |= \(bit)u; }\n"
                        out += "    }\n"
                        mayBeCached.insert(pe.slot)
                    }
                    if dstClearMask != 0 {
                        for k in 0..<propSlotCount where (dstClearMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                    }
                } else if let svAcc = svAccessAtPc[propPc] {
                    out += "    {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        int _hit = 1;\n"
                    out += "        if (__builtin_expect(_svOff_\(svAcc.groupId) != 0u, 1)) {\n"
                    out += "            uint32_t _sv; memcpy(&_sv, cage + _svOff_\(svAcc.groupId) + sizeof(ChObjectCell) + \(svAcc.slot * 4)u, 4);\n"
                    out += "            _out = ch_aot_unpack_sv(cage, _sv);\n"
                    out += "        } else {\n"
                    out += "            uint32_t _accFn = 0;\n"
                    out += "            _hit = ch_aot_get_prop_mega_ol(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                    emitPropMiss("            ")
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    if dstClearMask != 0 {
                        out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                        for k in 0..<propSlotCount where (dstClearMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                    }
                    if let slot = propSlot, a != b {
                        let bit: UInt32 = 1 << UInt32(slot)
                        out += "        if (__builtin_expect(_hit == 1, 1)) { _pcv_\(slot) = _out; _propValidMask |= \(bit)u; }\n"
                        mayBeCached.insert(slot)
                    }
                    out += "    }\n"
                } else {
                    out += "    {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        uint32_t _accFn = 0;\n"
                    if captureKnownObjPcs.contains(propPc) {
                        out += "        int _hit = \(siteFirstLookup)ch_aot_get_prop_mega_capture_obj(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn, &_koOff_\(b), &_koSh_\(b));\n"
                    } else if useKnownObjPcs.contains(propPc) {
                        out += "        int _hit = \(siteFirstLookup)ch_aot_get_prop_mega_known_obj(vm, fm, cage, vm->picEpoch, _koOff_\(b), _koSh_\(b), r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                    } else {
                        out += "        int _hit = \(siteFirstLookup)\(siteGetPropFn)(vm, fm, cage, vm->picEpoch, r\(b), \(atomId)u, &ics[\(icIdx)], &_out, &_accFn);\n"
                    }
                    emitPropMiss("        ")
                    out += "        r\(a) = _out;\n"
                    if dstClearMask != 0 {
                        out += "        _propValidMask &= ~\(dstClearMask)u;\n"
                        for k in 0..<propSlotCount where (dstClearMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                    }
                    if let slot = propSlot, a != b {
                        let bit: UInt32 = 1 << UInt32(slot)
                        out += "        if (__builtin_expect(_hit == 1, 1)) { _pcv_\(slot) = _out; _propValidMask |= \(bit)u; }\n"
                        mayBeCached.insert(slot)
                    }
                    out += "    }\n"
                }
                if sraGpEmittedJump {
                    out += "L_sra_gp_done_\(propPc): ;\n"
                }

            case UInt32(CH_OP_SET_PROP.rawValue):
                let setPc = pc
                let isSlim = !hasFullInlineOps(at: setPc)
                pc += 1
                let ext = fn.code[pc]
                let atomId = ext & 0xffff
                let icIdx = ext >> 16
                let rawAtom: UInt32 = atomId | (c != 0 ? 0x8000_0000 : 0)
                let primSvExpr: String? = switch knownPrimSV[b] {
                case .constLit(let lit): lit
                case .boolReg: "(r\(b) == CH_ETAG_TRUE ? CH_SV_TRUE : CH_SV_FALSE)"
                case nil: nil
                }
                if let svAcc = svAccessAtPc[setPc] {
                    let setSlot = hasPropCache ? propSlotByKey[(UInt64(a) << 32) | UInt64(atomId)] : nil
                    out += "    {\n"
                    if let pSv = primSvExpr {
                        out += "        if (__builtin_expect(_svOff_\(svAcc.groupId) != 0u, 1)) {\n"
                        out += "            uint32_t _psv = \(pSv);\n"
                        out += "            memcpy(cage + _svOff_\(svAcc.groupId) + sizeof(ChObjectCell) + \(svAcc.slot * 4)u, &_psv, 4);\n"
                        if hasPropCache, let atomMask = propMaskByAtom[atomId], atomMask != 0 {
                            out += "            _propValidMask &= ~\(atomMask)u;\n"
                        }
                        if let slot = setSlot {
                            let bit: UInt32 = 1 << UInt32(slot)
                            out += "            _pcv_\(slot) = r\(b); _propValidMask |= \(bit)u;\n"
                        }
                        out += "        } else {\n"
                    } else {
                        out += "        if (__builtin_expect(_svOff_\(svAcc.groupId) != 0u && ch_aot_store_slot_owned(vm, cage, _svOff_\(svAcc.groupId), _svFl_\(svAcc.groupId), _svOff_\(svAcc.groupId) + (uint32_t)sizeof(ChObjectCell) + \(svAcc.slot * 4)u, r\(b)), 1)) {\n"
                        if hasPropCache, let atomMask = propMaskByAtom[atomId], atomMask != 0 {
                            out += "            _propValidMask &= ~\(atomMask)u;\n"
                        }
                        if let slot = setSlot {
                            let bit: UInt32 = 1 << UInt32(slot)
                            out += "            _pcv_\(slot) = r\(b); _propValidMask |= \(bit)u;\n"
                        }
                        out += "        } else {\n"
                    }
                    out += "            uint32_t _accFn = 0;\n"
                    out += "            int _hit = ch_aot_set_prop_ol(vm, vm->picEpoch, r\(a), r\(b), &ics[\(icIdx)], &_accFn);\n"
                    out += "            if (__builtin_expect(_hit != 1, 0)) {\n"
                    emitSpillMask(spillMask, "                ")
                    out += "                int32_t _st = ch_aot_set_prop_slow(vm, fp, _hit, r\(a), \(rawAtom)u, r\(b), &ics[\(icIdx)], _accFn);\n"
                    emitReloadMask(reloadEndMask, "                ")
                    emitCheckStatus("_st", indent: "                ")
                    out += "            }\n"
                    if hasPropCache {
                        let atomMask = propMaskByAtom[atomId] ?? 0
                        if atomMask != 0 || setSlot != nil {
                            out += "            else {\n"
                            if atomMask != 0 {
                                out += "                _propValidMask &= ~\(atomMask)u;\n"
                                for k in 0..<propSlotCount where (atomMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                            }
                            if let slot = setSlot {
                                let bit: UInt32 = 1 << UInt32(slot)
                                out += "                _pcv_\(slot) = r\(b); _propValidMask |= \(bit)u;\n"
                                mayBeCached.insert(slot)
                            }
                            out += "            }\n"
                        }
                    }
                    for sg in 0..<shapeViewGroupCount where sg != svAcc.groupId && svEntryGroupIds.contains(sg) && svGroupObjReg[sg] != a {
                        out += "            if (__builtin_expect((CH_PTAG_OBJECT | (uint64_t)_svOff_\(sg)) == r\(a), 0)) _svOff_\(sg) = 0u;\n"
                    }
                    out += "        }\n"
                    out += "    }\n"
                } else {
                    out += "    {\n"
                    out += "        uint32_t _accFn = 0;\n"
                    if !useCompactOps, !isSlim, let pSv = primSvExpr {
                        out += "        int _hit = ch_aot_set_prop_prim(vm, vm->picEpoch, r\(a), \(pSv), r\(b), &ics[\(icIdx)], &_accFn);\n"
                    } else {
                        let setPropFn = useCompactOps ? "ch_aot_set_prop_ol" : isSlim ? "ch_aot_set_prop_slim" : "ch_aot_set_prop"
                        out += "        int _hit = \(setPropFn)(vm, vm->picEpoch, r\(a), r\(b), &ics[\(icIdx)], &_accFn);\n"
                    }
                    out += "        if (__builtin_expect(_hit != 1, 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_aot_set_prop_slow(vm, fp, _hit, r\(a), \(rawAtom)u, r\(b), &ics[\(icIdx)], _accFn);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "        }\n"
                    if hasPropCache {
                        let atomMask = propMaskByAtom[atomId] ?? 0
                        let setSlot = propSlotByKey[(UInt64(a) << 32) | UInt64(atomId)]
                        if atomMask != 0 || setSlot != nil {
                            out += "        else {\n"
                            if atomMask != 0 {
                                out += "            _propValidMask &= ~\(atomMask)u;\n"
                                for k in 0..<propSlotCount where (atomMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                            }
                            if let slot = setSlot {
                                let bit: UInt32 = 1 << UInt32(slot)
                                out += "            _pcv_\(slot) = r\(b); _propValidMask |= \(bit)u;\n"
                                mayBeCached.insert(slot)
                            }
                            out += "        }\n"
                        }
                    }
                    // Keep this after the `else` above: a statement between `if (_hit != 1) { ... }` and
                    // its `else` would bind the `else` to a different `if`.
                    for sg in 0..<shapeViewGroupCount where svEntryGroupIds.contains(sg) {
                        out += "        if (__builtin_expect((CH_PTAG_OBJECT | (uint64_t)_svOff_\(sg)) == r\(a), 0)) _svOff_\(sg) = 0u;\n"
                    }
                    out += "    }\n"
                }

            case UInt32(CH_OP_GET_ELEM.rawValue):
                let siteGetElemFn = !useCompactOps && calleeHints.privateNames.elements[fnId]?.contains(pc) == true
                    ? "ch_aot_get_private" : (!useCompactOps && kn.contains(c)) ? "ch_aot_get_elem_idx" : getElemFn
                if virtualArgRegs.contains(b) {
                    out += "    {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        if (__builtin_expect(r\(b) == CH_ETAG_EMPTY, 1)) {\n"
                    out += "            uint32_t _vIdx;\n"
                    out += "            if (__builtin_expect(ch_is_number(r\(c)) && ch_aot_array_index(ch_u64_to_f64(r\(c)), &_vIdx) && _vIdx < fp->argc, 1)) {\n"
                    out += "                _out = fp->argPtr[_vIdx];\n"
                    out += "            } else {\n"
                    emitSpillMask(spillMask, "                ")
                    out += "                uint64_t _matArgs = CH_ETAG_UNDEFINED;\n"
                    out += "                uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                    out += "                int32_t _st = ch_slow_new_arguments(vm, fp, 0xffffu, &_matArgs);\n"
                    out += "                if (__builtin_expect(_st == CH_DISPATCH_OK, 1)) {\n"
                    out += "                    uint64_t _matKey = fregs[\(c)];\n"
                    out += "                    _st = ch_slow_get_elem(vm, _matArgs, _matKey, &_slowOut);\n"
                    out += "                }\n"
                    emitReloadMask(reloadEndMask, "                ")
                    emitCheckStatus("_st", indent: "                ")
                    out += "                _out = _slowOut;\n"
                    out += "            }\n"
                    out += "        } else if (__builtin_expect(!\(siteGetElemFn)(vm, cage, r\(b), r\(c), &_out), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_get_elem(vm, r\(b), r\(c), &_slowOut);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            _out = _slowOut;\n"
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                } else {
                    out += "    {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        if (__builtin_expect(!\(siteGetElemFn)(vm, cage, r\(b), r\(c), &_out), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_get_elem(vm, r\(b), r\(c), &_slowOut);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            _out = _slowOut;\n"
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_SET_ELEM.rawValue):
                let siteSetElemFn = !useCompactOps && calleeHints.privateNames.elements[fnId]?.contains(pc) == true
                    ? "ch_aot_set_private" : setElemFn
                out += "    if (__builtin_expect(!\(siteSetElemFn)(vm, r\(a), r\(b), r\(c)), 0)) {\n"
                emitSpillMask(spillMask)
                out += "        int32_t _st = ch_slow_set_elem(vm, r\(a), r\(b), r\(c));\n"
                emitReloadMask(reloadEndMask)
                emitCheckStatus("_st")
                out += "    }\n"
                for sg in 0..<shapeViewGroupCount where svEntryGroupIds.contains(sg) {
                    out += "    if (__builtin_expect((CH_PTAG_OBJECT | (uint64_t)_svOff_\(sg)) == r\(a), 0)) _svOff_\(sg) = 0u;\n"
                }

            case UInt32(CH_OP_GET_LENGTH.rawValue):
                out += "    {\n"
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                if virtualArgRegs.contains(b) {
                    out += "        int _hit = 1;\n"
                    out += "        if (__builtin_expect(r\(b) == CH_ETAG_EMPTY, 1)) _out = ch_f64_to_u64_nonan((double)fp->argc);\n"
                    out += "        else _hit = ch_aot_get_length(vm, cage, r\(b), &_out);\n"
                } else {
                    out += "        int _hit = ch_aot_get_length(vm, cage, r\(b), &_out);\n"
                }
                out += "        if (__builtin_expect(_hit != 1, 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            uint64_t _slowOut = _out;\n"
                out += "            int32_t _st = ch_aot_get_length_slow(vm, fp, _hit, r\(b), &_slowOut);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "            _out = _slowOut;\n"
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_ARRAY_PUSH.rawValue):
                out += "    if (__builtin_expect(!ch_array_push_fast(vm, r\(a), r\(b)), 0)) {\n"
                emitSpillMask(spillMask)
                out += "        int32_t _st = ch_slow_array_push(vm, r\(a), r\(b));\n"
                emitReloadMask(reloadEndMask)
                emitCheckStatus("_st")
                out += "    }\n"

            case UInt32(CH_OP_NEW_CLOSURE.rawValue):
                out += "    {\n"
                if closureTargets.isLinked {
                    out += "        uint32_t _gfn = vm->funcs[_curFnId].closureBase + \(bx)u;\n"
                } else {
                    out += "        uint32_t _gfn = (_curFnId - \(fnId)u) + \(closureTargets.id(fn, bx))u;\n"
                }
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_new_closure_fast(vm, _gfn, &_out), 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                out += "            int32_t _st = ch_slow_new_closure(vm, _gfn, &_slowOut);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "            _out = _slowOut;\n"
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
                out += "    {\n"
                out += "        uint32_t _sv;\n"
                out += "        if (!ch_try_pack_sv_fast(vm, r\(c), &_sv)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            int32_t _st = ch_slow_box_double(vm, ch_u64_to_f64(r\(c)), &_sv);\n"
                emitReloadMask(reloadMidMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "        }\n"
                out += "        uint32_t _off = ch_as_ptr(r\(a));\n"
                out += "        memcpy(cage + _off + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, &_sv, 4);\n"
                out += "        ch_check_write_barrier(vm, _off, _sv);\n"
                out += "    }\n"

            case UInt32(CH_OP_GET_UPVAL.rawValue):
                out += "    {\n"
                out += "        uint32_t _sv;\n"
                out += "        memcpy(&_sv, cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4);\n"
                if calleeHints.privateNames.upvalues[fnId]?.contains(b) == true ||
                    pc + 1 < fn.code.count && (fn.code[pc + 1] & 0xff) == UInt32(CH_OP_LOAD_CELL.rawValue) {
                    out += "        r\(a) = (__builtin_expect((_sv & CH_STAG_MASK) == CH_STAG_CELL, 1)) ? (CH_PTAG_CELL | (uint64_t)(_sv & ~7u)) : ch_aot_unpack_sv(cage, _sv);\n"
                } else {
                    out += "        r\(a) = ch_aot_unpack_sv(cage, _sv);\n"
                }
                emitCapturedPathRoot(at: pc, reg: a)
                out += "    }\n"

            case UInt32(CH_OP_NEW_CELL.rawValue):
                out += "    {\n"
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        if (__builtin_expect(!ch_new_cell_fast(vm, r\(b), &_out), 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                out += "            int32_t _st = ch_slow_new_cell(vm, r\(b), &_slowOut);\n"
                emitReloadMask(reloadEndMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "            _out = _slowOut;\n"
                out += "        }\n"
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_LOAD_CELL.rawValue):
                needsTdzThrowLabel = true
                out += "    {\n"
                out += "        uint32_t _sv;\n"
                out += "        memcpy(&_sv, cage + ch_as_ptr(r\(b)) + offsetof(ChUpvalCell, slot), 4);\n"
                out += "        if (__builtin_expect(_sv == CH_SV_EMPTY, 0)) goto L_tdz_throw;\n"
                out += "        r\(a) = ch_aot_unpack_sv(cage, _sv);\n"
                emitCapturedPathRoot(at: pc, reg: a)
                out += "    }\n"

            case UInt32(CH_OP_STORE_CELL.rawValue):
                out += "    {\n"
                if c != 0 {
                    needsTdzThrowLabel = true
                    out += "        uint32_t _prevSv;\n"
                    out += "        memcpy(&_prevSv, cage + ch_as_ptr(r\(a)) + offsetof(ChUpvalCell, slot), 4);\n"
                    out += "        if (__builtin_expect(_prevSv == CH_SV_EMPTY, 0)) goto L_tdz_throw;\n"
                }
                out += "        uint32_t _sv;\n"
                out += "        if (!ch_try_pack_sv_fast(vm, r\(b), &_sv)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            int32_t _st = ch_slow_box_double(vm, ch_u64_to_f64(r\(b)), &_sv);\n"
                emitReloadMask(reloadMidMask, "            ")
                emitCheckStatus("_st", indent: "            ")
                out += "        }\n"
                out += "        uint32_t _off = ch_as_ptr(r\(a));\n"
                out += "        memcpy(cage + _off + offsetof(ChUpvalCell, slot), &_sv, 4);\n"
                out += "        ch_check_write_barrier(vm, _off, _sv);\n"
                out += "    }\n"

            case UInt32(CH_OP_GET_GLOBAL.rawValue):
                let gPc = pc
                pc += 1
                let ext = fn.code[pc]
                let atomId = ext & 0xffff
                let icIdx = ext >> 16
                let gSlot = hasPropCache ? propPathAtPc[gPc]?.slot : nil
                if let slot = gSlot, mayBeCached.contains(slot) {
                    let bit: UInt32 = 1 << UInt32(slot)
                    out += "    if (__builtin_expect((_propValidMask & \(bit)u) != 0u, 1)) {\n"
                    out += "        r\(a) = _pcv_\(slot);\n"
                    out += "    } else {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        int _ghit = \(getGlobalFn(at: gPc))(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(icIdx)], &_out);\n"
                    out += "        if (__builtin_expect(!_ghit, 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_get_global(vm, \(atomId)u, &ics[\(icIdx)], &_slowOut);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            _out = _slowOut;\n"
                    out += "        } else {\n"
                    out += "            _pcv_\(slot) = _out; _propValidMask |= \(bit)u;\n"
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                } else if let slot = gSlot {
                    let bit: UInt32 = 1 << UInt32(slot)
                    out += "    {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        int _ghit = \(getGlobalFn(at: gPc))(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(icIdx)], &_out);\n"
                    out += "        if (__builtin_expect(!_ghit, 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_get_global(vm, \(atomId)u, &ics[\(icIdx)], &_slowOut);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            _out = _slowOut;\n"
                    out += "        } else {\n"
                    out += "            _pcv_\(slot) = _out; _propValidMask |= \(bit)u;\n"
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                    mayBeCached.insert(slot)
                } else {
                    out += "    {\n"
                    out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "        if (__builtin_expect(!\(getGlobalFn(at: gPc))(vm, cage, vm->picEpoch, vm->globalObj, vm->globalLexEnv, &ics[\(icIdx)], &_out), 0)) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _slowOut = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_get_global(vm, \(atomId)u, &ics[\(icIdx)], &_slowOut);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            _out = _slowOut;\n"
                    out += "        }\n"
                    out += "        r\(a) = _out;\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_SET_GLOBAL.rawValue):
                pc += 1
                let ext = fn.code[pc]
                let atomId = ext & 0xffff
                let icIdx = ext >> 16
                out += "    if (__builtin_expect(!\(setGlobalFn)(vm, vm->picEpoch, r\(a), &ics[\(icIdx)]), 0)) {\n"
                emitSpillMask(spillMask, "        ")
                out += "        int32_t _st = ch_slow_set_global(vm, \(atomId)u, r\(a), &ics[\(icIdx)]);\n"
                emitReloadMask(reloadEndMask, "        ")
                emitCheckStatus("_st", indent: "        ")
                out += "    }\n"

            case UInt32(CH_OP_CALL.rawValue):
                let dstIsDead = (liveness != nil && pcToInstIdx[pc] != nil) ? !liveness!.liveOut[pcToInstIdx[pc]!].contains(a) : false
                let tcoInfo: SelfTcoInfo? = selfTailCallPcs[pc].map { SelfTcoInfo(numParams: paramCount, nregs: nregs, usesThis: fnUsesThis, isRegEntry: isRegEntry, isProperTailCall: $0, knownObjCandidates: knownObjCandidates, shapeViewGroupCount: shapeViewGroupCount) }
                lastCallWasPureFast = emitCall(dst: a, calleeReg: b, argc: c, methodAtom: nil, icIdx: nil, hasExplicitThis: false, nregs: nregs, scalarRegs: scalarRegs, useCompactOps: useCompactOps, isSlim: !hasFullInlineOps(at: pc), hasPropCache: hasPropCache, dstIsDead: dstIsDead, knownNums: kn, spillMask: spillMask, reloadMidMask: reloadMidMask, reloadEndMask: reloadEndMask, liveOutMask: liveOutMask, curFnId: fnId, callPc: pc, module: module, prefix: prefix, regEntryMask: regEntryMask, reg6EntryMask: reg6EntryMask, liveMaskSafe: liveMaskSafe, unboxedSpecs: unboxedSpecs, inlineLeaves: inlineLeaves, inlineLeavesById: inlineLeavesById, directCandidates: callCandidatesAtPc[pc] ?? [], globalHint: callGlobalNameAtPc[pc], selfTco: tcoInfo, sraPlan: sraPlan, sraModule: sraModule, mayBeSra: &mayBeSra, usedInlineLeafIds: &usedInlineLeafIds, usedSraLeafIds: &usedSraLeafIds, usedSraLayoutIds: &usedSraLayoutIds, into: &out)

            case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                let dstIsDead = (liveness != nil && pcToInstIdx[pc] != nil) ? !liveness!.liveOut[pcToInstIdx[pc]!].contains(a) : false
                let tcoInfo: SelfTcoInfo? = selfTailCallPcs[pc].map { SelfTcoInfo(numParams: paramCount, nregs: nregs, usesThis: fnUsesThis, isRegEntry: isRegEntry, isProperTailCall: $0, knownObjCandidates: knownObjCandidates, shapeViewGroupCount: shapeViewGroupCount) }
                lastCallWasPureFast = emitCall(dst: a, calleeReg: b, argc: c, methodAtom: nil, icIdx: nil, hasExplicitThis: true, nregs: nregs, scalarRegs: scalarRegs, useCompactOps: useCompactOps, isSlim: !hasFullInlineOps(at: pc), hasPropCache: hasPropCache, dstIsDead: dstIsDead, knownNums: kn, spillMask: spillMask, reloadMidMask: reloadMidMask, reloadEndMask: reloadEndMask, liveOutMask: liveOutMask, curFnId: fnId, callPc: pc, module: module, prefix: prefix, regEntryMask: regEntryMask, reg6EntryMask: reg6EntryMask, liveMaskSafe: liveMaskSafe, unboxedSpecs: unboxedSpecs, inlineLeaves: inlineLeaves, inlineLeavesById: inlineLeavesById, directCandidates: callCandidatesAtPc[pc] ?? [], propNameHint: callPropNameAtPc[pc], selfTco: tcoInfo, sraPlan: sraPlan, sraModule: sraModule, mayBeSra: &mayBeSra, usedInlineLeafIds: &usedInlineLeafIds, usedSraLeafIds: &usedSraLeafIds, usedSraLayoutIds: &usedSraLayoutIds, into: &out)

            case UInt32(CH_OP_CALL_METHOD.rawValue):
                let callPc = pc
                let dstIsDead = (liveness != nil && pcToInstIdx[callPc] != nil) ? !liveness!.liveOut[pcToInstIdx[callPc]!].contains(a) : false
                pc += inst.len - 1
                let atomId = inst.extAtom
                let icIdx = inst.extIC
                let tcoInfo: SelfTcoInfo? = selfTailCallPcs[callPc].map { SelfTcoInfo(numParams: paramCount, nregs: nregs, usesThis: fnUsesThis, isRegEntry: isRegEntry, isProperTailCall: $0, knownObjCandidates: knownObjCandidates, shapeViewGroupCount: shapeViewGroupCount) }
                lastCallWasPureFast = emitCall(dst: a, calleeReg: b, argc: c, methodAtom: atomId, icIdx: icIdx, hasExplicitThis: false, nregs: nregs, scalarRegs: scalarRegs, useCompactOps: useCompactOps, isSlim: !hasFullInlineOps(at: pc), hasPropCache: hasPropCache, isClosureReceiverHint: callMethodClosureHintAtPc.contains(callPc), dstIsDead: dstIsDead, knownNums: kn, spillMask: spillMask, reloadMidMask: reloadMidMask, reloadEndMask: reloadEndMask, liveOutMask: liveOutMask, curFnId: fnId, callPc: callPc, module: module, prefix: prefix, regEntryMask: regEntryMask, reg6EntryMask: reg6EntryMask, liveMaskSafe: liveMaskSafe, unboxedSpecs: unboxedSpecs, inlineLeaves: inlineLeaves, inlineLeavesById: inlineLeavesById, directCandidates: callCandidatesAtPc[callPc] ?? [], selfTco: tcoInfo, sraPlan: sraPlan, sraModule: sraModule, mayBeSra: &mayBeSra, usedInlineLeafIds: &usedInlineLeafIds, usedSraLeafIds: &usedSraLeafIds, usedSraLayoutIds: &usedSraLayoutIds, into: &out)

            case UInt32(CH_OP_CONSTRUCT.rawValue):
                lastCallWasPureFast = emitConstruct(dst: a, calleeReg: b, argc: c, nregs: nregs, scalarRegs: scalarRegs, useCompactOps: useCompactOps, hasPropCache: hasPropCache, spillMask: spillMask, reloadEndMask: reloadEndMask, liveOutMask: liveOutMask, curFnId: fnId, ctorPc: pc, module: module, prefix: prefix, ctorLeavesById: ctorLeavesById, forwardingWrappers: forwardingWrappers, directCandidates: callCandidatesAtPc[pc] ?? [], globalHint: callGlobalNameAtPc[pc], sraPlan: sraPlan, mayBeSra: &mayBeSra, usedCtorLeafIds: &usedCtorLeafIds, usedForwardingWrapperIds: &usedForwardingWrapperIds, usedSraLayoutIds: &usedSraLayoutIds, into: &out)

            case UInt32(CH_OP_TYPEOF.rawValue):
                out += "    r\(a) = ch_typeof_fast(vm, cage, r\(b));\n"

            case UInt32(CH_OP_RET.rawValue):
                out += "    CH_RET_OK(r\(a));\n"

            case UInt32(CH_OP_THROW.rawValue):
                out += "    vm->exception = r\(a);\n"
                out += "    goto L_unwind_throw;\n"

            case UInt32(CH_OP_ENTER_TRY.rawValue):
                let target = pc + 1 + sbx
                out += "    if (fp->tryDepth < CH_MAX_TRY_DEPTH) {\n"
                out += "        ChTryHandler *_h = &ch_frame_try_stack(vm, fp)[fp->tryDepth++];\n"
                out += "        _h->excReg = \(a)u;\n"
                out += "        _h->catchPc = \(target)u;\n"
                out += "    }\n"

            case UInt32(CH_OP_LEAVE_TRY.rawValue):
                if let loop = forOfLoops.byEndPc[pc], let step = fusedIterSteps[loop.stepPc] {
                    if sraPlan != nil && !mayBeSra.isEmpty { out += "    CH_SRA_MAT_ALL(\(sraLive));\n"; mayBeSra.removeAll(keepingCapacity: true) }
                    if hasPropCache { out += "    _propValidMask = 0u;\n"; mayBeCached.removeAll(keepingCapacity: true) }
                    emitForOfNext(loop, step: step, compact: useCompactOps, into: &out)
                }
                out += "    if (fp->tryDepth > 0) fp->tryDepth--;\n"

            case UInt32(CH_OP_INC_REG.rawValue):
                if kn.contains(a) {
                    out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) + 1.0);\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_number(r\(a)), 1)) {\n"
                    out += "        r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) + 1.0);\n"
                    out += "    } else {\n"
                    if c == Int(CH_UPDATE_KEEP_OLD) {
                        // The slow path also writes ToNumeric(old value) to B.
                        out += "        {\n"
                        emitSpillMask(spillMask, "            ")
                        out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                        out += "            int32_t _st = ch_slow_to_numeric(vm, r\(a), &_out);\n"
                        emitReloadMask(reloadEndMask, "            ")
                        emitCheckStatus("_st", indent: "            ")
                        out += "            r\(b) = _out;\n"
                        out += "        }\n"
                        out += "        if (__builtin_expect(ch_is_number(r\(b)), 1)) {\n"
                        out += "            r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) + 1.0);\n"
                        out += "        } else {\n"
                        emitSpillMask(spillMask, "            ")
                        out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                        out += "            int32_t _st = ch_slow_binary_op(vm, CH_OP_INC_REG, r\(b), CH_ETAG_UNDEFINED, &_out);\n"
                        emitReloadMask(reloadEndMask, "            ")
                        emitCheckStatus("_st", indent: "            ")
                        out += "            r\(a) = _out;\n"
                        out += "        }\n"
                        out += "    }\n"
                        break
                    }
                    out += "        double _n = 0.0;\n"
                    out += "        if (__builtin_expect(ch_try_prim_to_number(r\(a), &_n), 1)) {\n"
                    out += "            r\(a) = ch_f64_to_u64(_n + 1.0);\n"
                    out += "        } else if (ch_may_be_bigint(r\(a))) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_binary_op(vm, CH_OP_INC_REG, r\(a), CH_ETAG_UNDEFINED, &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = _out;\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_to_number(vm, r\(a), &_n);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = ch_f64_to_u64(_n + 1.0);\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_LOAD_THIS.rawValue):
                let thisExpr = isLazyReg ? "_curThisVal" : "fp->thisVal"
                if b == 3 {
                    out += "    r\(a) = fp->newTarget;\n"
                } else if b == 2 {
                    out += "    r\(a) = CH_PTAG_CLOSURE | (uint64_t)_curClOff;\n"
                } else if b != 0 {
                    out += "    r\(a) = \(thisExpr);\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_object(\(thisExpr)), 1)) {\n"
                    out += "        r\(a) = \(thisExpr);\n"
                    out += "    } else if (\(thisExpr) == CH_ETAG_UNDEFINED || \(thisExpr) == CH_ETAG_NULL) {\n"
                    out += "        r\(a) = CH_PTAG_OBJECT | (uint64_t)vm->globalObj;\n"
                    out += "    } else if (ch_is_closure(\(thisExpr))) {\n"
                    out += "        r\(a) = \(thisExpr);\n"
                    out += "    } else {\n"
                    emitSpillMask(spillMask)
                    out += "        uint64_t _boxed = CH_ETAG_UNDEFINED;\n"
                    out += "        int32_t _st = ch_slow_box_this(vm, \(thisExpr), &_boxed);\n"
                    emitReloadMask(reloadEndMask)
                    emitCheckStatus("_st")
                    out += "        fp->thisVal = _boxed;\n"
                    if isLazyReg {
                        out += "        _curThisVal = _boxed;\n"
                    }
                    out += "        r\(a) = _boxed;\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_INSTANCEOF.rawValue):
                out += "    {\n"
                out += "        int _io = ch_aot_instanceof_inline(vm, cage, r\(b), r\(c));\n"
                out += "        if (__builtin_expect(_io < 0, 0)) {\n"
                emitSpillMask(spillMask, "            ")
                out += "            _io = ch_slow_instance_of(vm, r\(b), r\(c));\n"
                emitReloadMask(reloadEndMask, "            ")
                out += "            if (__builtin_expect(_io < 0, 0)) {\n"
                emitCheckStatus("CH_DISPATCH_THROW", indent: "                ")
                out += "            }\n"
                out += "        }\n"
                out += "        r\(a) = _io ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
                out += "    }\n"

            case UInt32(CH_OP_SET_PROTO.rawValue):
                out += "    {\n"
                emitSpillMask(spillMask)
                out += "        int32_t _st = ch_slow_set_proto(vm, r\(a), r\(b));\n"
                emitReloadMask(reloadEndMask)
                emitCheckStatus("_st")
                out += "    }\n"

            case UInt32(CH_OP_SUPER_INIT.rawValue):
                out += "    r\(a) = r\(b);\n"

            case UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
                // `fp->argPtr` can point to `fregs`, so the arguments after the last parameter can be in
                // the registers of local variables. The compiler emits this instruction first. No local
                // variable has a value yet, and a spill of one would overwrite an argument.
                // @ref LLP 0004#arguments-in-registers -- spill only the parameters here
                var parameterMask = RegSet()
                for p in 0..<min(Int(fn.numParams), nregs) { parameterMask.insert(p) }
                out += "    {\n"
                emitSpillMask(pc == 0 ? spillMask.intersection(parameterMask) : spillMask)
                out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
                out += "        int32_t _st = ch_slow_new_arguments(vm, fp, \(bx)u, &_out);\n"
                emitReloadMask(pc == 0 ? reloadEndMask.intersection(parameterMask) : reloadEndMask)
                emitCheckStatus("_st")
                out += "        r\(a) = _out;\n"
                out += "    }\n"

            case UInt32(CH_OP_BIT_NOT.rawValue):
                if kn.contains(b) {
                    out += "    r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(r\(b)))));\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_number(r\(b)), 1)) {\n"
                    out += "        r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(ch_u64_to_f64(r\(b)))));\n"
                    out += "    } else {\n"
                    out += "        double _ln = 0.0;\n"
                    out += "        if (__builtin_expect(ch_try_prim_to_number(r\(b), &_ln), 1)) {\n"
                    out += "            r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(_ln)));\n"
                    out += "        } else if (ch_may_be_bigint(r\(b))) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_binary_op(vm, CH_OP_BIT_NOT, r\(b), CH_ETAG_UNDEFINED, &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = _out;\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_to_number(vm, r\(b), &_ln);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = ch_f64_to_u64_nonan((double)(~ch_f64_to_i32(_ln)));\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            case UInt32(CH_OP_DEC_REG.rawValue):
                if kn.contains(a) {
                    out += "    r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) - 1.0);\n"
                } else {
                    out += "    if (__builtin_expect(ch_is_number(r\(a)), 1)) {\n"
                    out += "        r\(a) = ch_box_arith_result(ch_u64_to_f64(r\(a)) - 1.0);\n"
                    out += "    } else {\n"
                    if c == Int(CH_UPDATE_KEEP_OLD) {
                        // The slow path also writes ToNumeric(old value) to B.
                        out += "        {\n"
                        emitSpillMask(spillMask, "            ")
                        out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                        out += "            int32_t _st = ch_slow_to_numeric(vm, r\(a), &_out);\n"
                        emitReloadMask(reloadEndMask, "            ")
                        emitCheckStatus("_st", indent: "            ")
                        out += "            r\(b) = _out;\n"
                        out += "        }\n"
                        out += "        if (__builtin_expect(ch_is_number(r\(b)), 1)) {\n"
                        out += "            r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) - 1.0);\n"
                        out += "        } else {\n"
                        emitSpillMask(spillMask, "            ")
                        out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                        out += "            int32_t _st = ch_slow_binary_op(vm, CH_OP_DEC_REG, r\(b), CH_ETAG_UNDEFINED, &_out);\n"
                        emitReloadMask(reloadEndMask, "            ")
                        emitCheckStatus("_st", indent: "            ")
                        out += "            r\(a) = _out;\n"
                        out += "        }\n"
                        out += "    }\n"
                        break
                    }
                    out += "        double _n = 0.0;\n"
                    out += "        if (__builtin_expect(ch_try_prim_to_number(r\(a), &_n), 1)) {\n"
                    out += "            r\(a) = ch_f64_to_u64(_n - 1.0);\n"
                    out += "        } else if (ch_may_be_bigint(r\(a))) {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "            int32_t _st = ch_slow_binary_op(vm, CH_OP_DEC_REG, r\(a), CH_ETAG_UNDEFINED, &_out);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = _out;\n"
                    out += "        } else {\n"
                    emitSpillMask(spillMask, "            ")
                    out += "            int32_t _st = ch_slow_to_number(vm, r\(a), &_n);\n"
                    emitReloadMask(reloadEndMask, "            ")
                    emitCheckStatus("_st", indent: "            ")
                    out += "            r\(a) = ch_f64_to_u64(_n - 1.0);\n"
                    out += "        }\n"
                    out += "    }\n"
                }

            default:
                break
            }
            if let lv = liveness {
                let idx = instIdx
                if let sp = sraPlan,
                   op != UInt32(CH_OP_MOVE.rawValue) &&
                   op != UInt32(CH_OP_CALL.rawValue) &&
                   op != UInt32(CH_OP_CALL_THIS.rawValue) &&
                   op != UInt32(CH_OP_TAIL_CALL.rawValue) &&
                   op != UInt32(CH_OP_CALL_METHOD.rawValue) &&
                   op != UInt32(CH_OP_CONSTRUCT.rawValue) {
                    for tr in sp.trackedRegs where mayBeSra.contains(tr) && lv.defs[idx].contains(tr) {
                        out += "    _sraRef_\(tr) = 0u;\n"
                        mayBeSra.remove(tr)
                    }
                }
                if let sp = sraPlan, !mayBeSra.isEmpty,
                   op != UInt32(CH_OP_JMP.rawValue) &&
                   op != UInt32(CH_OP_RET.rawValue) &&
                   op != UInt32(CH_OP_THROW.rawValue) &&
                   op != UInt32(CH_OP_SWITCH_INT.rawValue) &&
                   op != UInt32(CH_OP_SWITCH_STR.rawValue) {
                    for tr in sp.trackedRegs where mayBeSra.contains(tr) && !lv.liveOut[idx].contains(tr) {
                        out += "    _sraRef_\(tr) = 0u;\n"
                        mayBeSra.remove(tr)
                    }
                }
                let prevTagB = knownConstTag[b]
                let prevPrimB = knownPrimSV[b]
                for r in 0..<nregs where lv.defs[idx].contains(r) {
                    knownConstTag.removeValue(forKey: r)
                    knownPrimSV.removeValue(forKey: r)
                }
                if hasPropCache {
                    switch op {
                    case UInt32(CH_OP_GET_PROP.rawValue), UInt32(CH_OP_SET_PROP.rawValue):
                        break // handled inline above
                    case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                         UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_IMM.rawValue),
                         UInt32(CH_OP_LOAD_THIS.rawValue), UInt32(CH_OP_MOVE.rawValue),
                         UInt32(CH_OP_LOAD_STR.rawValue),
                         UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
                         UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
                         UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue),
                         UInt32(CH_OP_MUL.rawValue), UInt32(CH_OP_DIV.rawValue),
                         UInt32(CH_OP_MOD.rawValue), UInt32(CH_OP_NEG.rawValue),
                         UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                         UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                         UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                         UInt32(CH_OP_SHR.rawValue), UInt32(CH_OP_USHR.rawValue),
                         UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                         UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                         UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                         UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                         UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                         UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue),
                         UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                         UInt32(CH_OP_JMP_TRUE.rawValue), UInt32(CH_OP_RET.rawValue),
                         UInt32(CH_OP_GET_ELEM.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                         UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
                         UInt32(CH_OP_LOAD_CELL.rawValue):
                        var clearMask: UInt32 = 0
                        for r in 0..<nregs where lv.defs[idx].contains(r) {
                            clearMask |= propMaskByObjReg[r]
                        }
                        if clearMask != 0 {
                            out += "    _propValidMask &= ~\(clearMask)u;\n"
                            for k in 0..<propSlotCount where (clearMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                        }
                    case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_THIS.rawValue),
                         UInt32(CH_OP_TAIL_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
                         UInt32(CH_OP_CONSTRUCT.rawValue):
                        var clearMask: UInt32 = 0
                        for r in 0..<nregs where lv.defs[idx].contains(r) {
                            clearMask |= propMaskByObjReg[r]
                        }
                        if clearMask != 0 {
                            out += "    _propValidMask &= ~\(clearMask)u;\n"
                            for k in 0..<propSlotCount where (clearMask & (1 << UInt32(k))) != 0 { mayBeCached.remove(k) }
                        }
                        if !lastCallWasPureFast {
                            mayBeCached.removeAll(keepingCapacity: true)
                        }
                    default:
                        out += "    _propValidMask = 0u;\n"
                        mayBeCached.removeAll(keepingCapacity: true)
                    }
                }
                let prevStrB = knownStrings.contains(b)
                let prevStrAdd = (op == UInt32(CH_OP_ADD.rawValue)) && (knownStrings.contains(b) || knownStrings.contains(c))
                lv.defs[idx].forEach { knownStrings.remove($0) }
                switch op {
                case UInt32(CH_OP_LOAD_STR.rawValue):
                    knownStrings.insert(a)
                case UInt32(CH_OP_ADD.rawValue):
                    if prevStrAdd { knownStrings.insert(a) }
                case UInt32(CH_OP_LOAD_INT.rawValue):
                    let smi = (UInt32(bitPattern: Int32(sbx)) &<< 3) | UInt32(CH_STAG_SMI)
                    knownPrimSV[a] = .constLit("\(smi)u")
                case UInt32(CH_OP_LOAD_IMM.rawValue):
                    if b == 0 || b == 1 {
                        knownConstTag[a] = .nullish
                        knownPrimSV[a] = .constLit(b == 1 ? "CH_SV_NULL" : "CH_SV_UNDEFINED")
                    } else if b == 2 || b == 3 {
                        knownConstTag[a] = .bool
                        knownPrimSV[a] = .constLit(b == 3 ? "CH_SV_TRUE" : "CH_SV_FALSE")
                    } else if b == 4 {
                        knownPrimSV[a] = .constLit("CH_SV_EMPTY")
                    } else {
                        knownPrimSV[a] = .constLit("CH_SV_UNDEFINED")
                    }
                case UInt32(CH_OP_MOVE.rawValue):
                    if let t = prevTagB { knownConstTag[a] = t }
                    if let p = prevPrimB { knownPrimSV[a] = p }
                    if prevStrB { knownStrings.insert(a) }
                case UInt32(CH_OP_LT.rawValue), UInt32(CH_OP_LE.rawValue),
                     UInt32(CH_OP_GT.rawValue), UInt32(CH_OP_GE.rawValue),
                     UInt32(CH_OP_EQ.rawValue), UInt32(CH_OP_NEQ.rawValue),
                     UInt32(CH_OP_STRICT_EQ.rawValue), UInt32(CH_OP_STRICT_NEQ.rawValue),
                     UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_INSTANCEOF.rawValue):
                    knownConstTag[a] = .bool
                    knownPrimSV[a] = .boolReg
                default:
                    break
                }
            } else {
                knownConstTag.removeAll(keepingCapacity: true)
                knownPrimSV.removeAll(keepingCapacity: true)
                knownStrings.removeAll(keepingCapacity: true)
            }
            pc += 1
        }

        // Single-frame exception unwind handler (handles try/catch inside this AOT frame,
        // or returns CH_DISPATCH_THROW to let AOT or interpreted caller unwind).
        // Only the registers that a catch block reads are live here.
        var catchLive = RegSet()
        for cpc in catchPcs {
            if let lv = liveness, let idx = pcToInstIdx[cpc] { catchLive.formUnion(lv.liveIn[idx]) } else { catchLive = allRegsMask }
        }
        if sharesExit {
            out += "L_exit:\n"
            out += "    if (_exitSt != CH_DISPATCH_THROW) CH_RET_ST(_exitSt);\n"
        }
        out += "L_unwind_throw:\n"
        if !catchPcs.isEmpty {
            out += "    if (fp->tryDepth > 0) {\n"
            out += "        ChTryHandler _h = ch_frame_try_stack(vm, fp)[--fp->tryDepth];\n"
            emitSpillMask(catchLive)
            out += "        fregs[_h.excReg] = vm->exception;\n"
            emitReloadMask(catchLive)
            out += "        switch (_h.catchPc) {\n"
            for cpc in catchPcs.sorted() {
                out += "            case \(cpc)u: goto L_pc_\(cpc);\n"
            }
            out += "            default: break;\n"
            out += "        }\n"
            out += "    }\n"
        }
        out += "    CH_RET_ST(CH_DISPATCH_THROW);\n"
        if needsTdzThrowLabel {
            out += "L_tdz_throw:\n"
            out += "    {\n"
            out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
            emitSpillMask(catchLive)
            out += "        int32_t _st = ch_slow_binary_op(vm, CH_OP_LOAD_CELL, CH_ETAG_EMPTY, CH_ETAG_EMPTY, &_out);\n"
            emitReloadMask(catchLive)
            out += "        if (_st == CH_DISPATCH_THROW) goto L_unwind_throw;\n"
            out += "        CH_RET_ST(_st);\n"
            out += "    }\n"
        }
        out += "#undef CH_ENSURE_FRAME\n"
        out += "#undef CH_CLEAR_OBJ_CACHES\n"
        if let sp = sraPlan {
            for tr in sp.trackedRegs {
                out += "#undef _sraRef_\(tr)\n"
            }
            out += "#undef CH_SRA_MAT_SLOT_R\n"
            out += "#undef CH_SRA_MAT_SLOT\n"
        }
        out += "#undef CH_SRA_MAT_ALL\n"
        out += "#undef CH_SRA_MAT_SPILLED\n"
        out += "#undef CH_SET_LIVE_MASK\n"
        out += "#undef CH_RELOAD_THIS\n"
        out += "#undef CH_RET_OK\n"
        out += "#undef CH_RET_ST\n#undef CH_LEAVE\n"
        if !isRegEntry {
            for r in 0..<nregs where !scalarRegs.contains(r) {
                out += "#undef r\(r)\n"
            }
        }
        out += "}\n\n"
        if isRegEntry {
            let p0 = paramCount > 0 ? "fregs[0]" : "CH_ETAG_UNDEFINED"
            let p1 = paramCount > 1 ? "fregs[1]" : "CH_ETAG_UNDEFINED"
            let p2 = paramCount > 2 ? "fregs[2]" : "CH_ETAG_UNDEFINED"
            let p3 = paramCount > 3 ? "fregs[3]" : "CH_ETAG_UNDEFINED"
            out += "CH_AOT_FN CH_NOINLINE CH_COLD int32_t \(prefix)_fn_\(fnId)(ChVmState * __restrict vm, ChCallFrame * __restrict fp, uint64_t * __restrict outRet) {\n"
            out += "    uint64_t * __restrict fregs = fp->regs;\n"
            out += "    (void)fregs;\n"
            out += "    ChAotRegRet _rr;\n"
            if isReg6Entry {
                let p4 = paramCount > 4 ? "fregs[4]" : "CH_ETAG_UNDEFINED"
                let p5 = paramCount > 5 ? "fregs[5]" : "CH_ETAG_UNDEFINED"
                out += "    CH_NOINLINE_CALL _rr = \(prefix)_reg6_\(fnId)(vm, fregs, ((uint64_t)fp->fnId << 32) | (uint64_t)fp->closure | 1u, fp->thisVal, \(p0), \(p1), \(p2), \(p3), \(p4), \(p5));\n"
            } else {
                out += "    CH_NOINLINE_CALL _rr = \(prefix)_reg_\(fnId)(vm, fregs, ((uint64_t)fp->fnId << 32) | (uint64_t)fp->closure | 1u, fp->thisVal, \(p0), \(p1), \(p2), \(p3));\n"
            }
            out += "    fp->pad = 0u;\n"
            out += "    *outRet = _rr.val;\n"
            out += "    return _rr.status;\n"
            out += "}\n\n"
        }
        let needed = trees.lazy.filter { calledTrees.contains($0.startPc) }.flatMap(\.labels)
        return needed.allSatisfy(writtenLabels.contains) ? calledTrees : nil
    }

    struct RegSet: Equatable {
        var w0: UInt64 = 0, w1: UInt64 = 0, w2: UInt64 = 0, w3: UInt64 = 0

        @inline(__always) mutating func insert(_ r: Int) {
            guard r >= 0 && r < 256 else { return }
            let bit = UInt64(1) &<< (r & 63)
            switch r >> 6 {
            case 0: w0 |= bit
            case 1: w1 |= bit
            case 2: w2 |= bit
            default: w3 |= bit
            }
        }

        @inline(__always) mutating func remove(_ r: Int) {
            guard r >= 0 && r < 256 else { return }
            let mask = ~(UInt64(1) &<< (r & 63))
            switch r >> 6 {
            case 0: w0 &= mask
            case 1: w1 &= mask
            case 2: w2 &= mask
            default: w3 &= mask
            }
        }

        @inline(__always) func contains(_ r: Int) -> Bool {
            guard r >= 0 && r < 256 else { return false }
            let bit = UInt64(1) &<< (r & 63)
            switch r >> 6 {
            case 0: return (w0 & bit) != 0
            case 1: return (w1 & bit) != 0
            case 2: return (w2 & bit) != 0
            default: return (w3 & bit) != 0
            }
        }

        @inline(__always) mutating func formUnion(_ other: RegSet) {
            w0 |= other.w0; w1 |= other.w1; w2 |= other.w2; w3 |= other.w3
        }

        @inline(__always) mutating func formIntersection(_ other: RegSet) {
            w0 &= other.w0; w1 &= other.w1; w2 &= other.w2; w3 &= other.w3
        }

        @inline(__always) func union(_ other: RegSet) -> RegSet {
            RegSet(w0: w0 | other.w0, w1: w1 | other.w1, w2: w2 | other.w2, w3: w3 | other.w3)
        }

        @inline(__always) var isEmpty: Bool {
            (w0 | w1 | w2 | w3) == 0
        }

        @inline(__always) func intersection(_ other: RegSet) -> RegSet {
            RegSet(w0: w0 & other.w0, w1: w1 & other.w1, w2: w2 & other.w2, w3: w3 & other.w3)
        }

        @inline(__always) func subtracting(_ other: RegSet) -> RegSet {
            RegSet(w0: w0 & ~other.w0, w1: w1 & ~other.w1, w2: w2 & ~other.w2, w3: w3 & ~other.w3)
        }

        static func all(count: Int) -> RegSet {
            var s = RegSet()
            for r in 0..<min(count, 256) { s.insert(r) }
            return s
        }

        @inline(__always) func forEach(_ body: (Int) -> Void) {
            func visitWord(_ word: UInt64, base: Int) {
                var m = word
                while m != 0 {
                    let tz = m.trailingZeroBitCount
                    body(base + tz)
                    m &= m &- 1
                }
            }
            if w0 != 0 { visitWord(w0, base: 0) }
            if w1 != 0 { visitWord(w1, base: 64) }
            if w2 != 0 { visitWord(w2, base: 128) }
            if w3 != 0 { visitWord(w3, base: 192) }
        }
    }

    struct LivenessInfo {
        let liveIn: [RegSet]
        let liveOut: [RegSet]
        let uses: [RegSet]
        let defs: [RegSet]
    }

    static func computeLiveness(insts: [DecodedInst], nregs: Int, numParams: Int, catchPcs: Set<Int>) -> LivenessInfo {
        let count = insts.count
        var pcToIdx: [Int: Int] = [:]
        pcToIdx.reserveCapacity(count)
        for i in 0..<count { pcToIdx[insts[i].pc] = i }

        var uses = Array(repeating: RegSet(), count: count)
        var defs = Array(repeating: RegSet(), count: count)
        var succs = Array(repeating: [Int](), count: count)

        for i in 0..<count {
            let ins = insts[i]
            let op = ins.op
            let a = ins.a, b = ins.b, c = ins.c
            var u = RegSet()
            var d = RegSet()
            switch op {
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue):
                break
            case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
                 UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
                 UInt32(CH_OP_NEW_OBJECT.rawValue), UInt32(CH_OP_NEW_ARRAY.rawValue),
                 UInt32(CH_OP_NEW_OBJ_BUF.rawValue), UInt32(CH_OP_NEW_ARR_BUF.rawValue),
                 UInt32(CH_OP_NEW_CLOSURE.rawValue), UInt32(CH_OP_GET_UPVAL.rawValue),
                 UInt32(CH_OP_GET_GLOBAL.rawValue), UInt32(CH_OP_LOAD_THIS.rawValue):
                d.insert(a)
            case UInt32(CH_OP_LOAD_ARGUMENTS.rawValue):
                for p in 0..<min(numParams, nregs) { u.insert(p) }
                d.insert(a)
            case UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_NEG.rawValue),
                 UInt32(CH_OP_NOT.rawValue), UInt32(CH_OP_BIT_NOT.rawValue),
                 UInt32(CH_OP_TYPEOF.rawValue), UInt32(CH_OP_GET_LENGTH.rawValue),
                 UInt32(CH_OP_NEW_CELL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue),
                 UInt32(CH_OP_GET_PROP.rawValue):
                u.insert(b); d.insert(a)
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                u.insert(a); d.insert(a)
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
                 UInt32(CH_OP_INSTANCEOF.rawValue), UInt32(CH_OP_SUPER_INIT.rawValue):
                u.insert(b); u.insert(c); d.insert(a)
            case UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_ARRAY_PUSH.rawValue),
                 UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_PROTO.rawValue):
                u.insert(a); u.insert(b)
            case UInt32(CH_OP_SET_ELEM.rawValue):
                u.insert(a); u.insert(b); u.insert(c)
            case UInt32(CH_OP_SET_CL_UPVAL.rawValue):
                u.insert(a); u.insert(c)
            case UInt32(CH_OP_SET_GLOBAL.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue),
                 UInt32(CH_OP_JMP_TRUE.rawValue):
                u.insert(a)
            case UInt32(CH_OP_CALL.rawValue), UInt32(CH_OP_CALL_METHOD.rawValue),
                 UInt32(CH_OP_CONSTRUCT.rawValue):
                for r in b..<min(b + 1 + c, nregs) { u.insert(r) }
                d.insert(a)
            case UInt32(CH_OP_CALL_THIS.rawValue), UInt32(CH_OP_TAIL_CALL.rawValue):
                for r in b..<min(b + 2 + c, nregs) { u.insert(r) }
                d.insert(a)
            case UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
                u.insert(a)
            default:
                u = RegSet.all(count: nregs)
            }
            uses[i] = u
            defs[i] = d

            switch op {
            case UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue):
                break
            case UInt32(CH_OP_JMP.rawValue):
                if let t = pcToIdx[ins.pc + 1 + ins.sbx] { succs[i].append(t) }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue):
                if i + 1 < count { succs[i].append(i + 1) }
                if let t = pcToIdx[ins.pc + 1 + ins.sbx] { succs[i].append(t) }
            case UInt32(CH_OP_SWITCH_INT.rawValue), UInt32(CH_OP_SWITCH_STR.rawValue):
                for tPc in ins.switchTargets {
                    if let t = pcToIdx[tPc] { succs[i].append(t) }
                }
            default:
                if i + 1 < count { succs[i].append(i + 1) }
            }
        }

        let catchIdxs = catchPcs.compactMap { pcToIdx[$0] }
        var liveIn = Array(repeating: RegSet(), count: count)
        var liveOut = Array(repeating: RegSet(), count: count)
        var changed = true
        while changed {
            changed = false
            var catchLive = RegSet()
            for ci in catchIdxs { catchLive.formUnion(liveIn[ci]) }
            var i = count - 1
            while i >= 0 {
                var outSet = RegSet()
                for s in succs[i] { outSet.formUnion(liveIn[s]) }
                if !catchIdxs.isEmpty { outSet.formUnion(catchLive) }
                var inSet = uses[i].union(outSet.subtracting(defs[i]))
                if !catchIdxs.isEmpty { inSet.formUnion(catchLive) }
                if outSet != liveOut[i] || inSet != liveIn[i] {
                    liveOut[i] = outSet
                    liveIn[i] = inSet
                    changed = true
                }
                i -= 1
            }
        }
        return LivenessInfo(liveIn: liveIn, liveOut: liveOut, uses: uses, defs: defs)
    }

    /// Forward must-be-canonical-Number dataflow across the CFG.
    /// A register bit is 1 in `knownIn[i]` iff every reachable execution path to instruction `i`
    /// proves that register holds a canonical IEEE-754 Number (< CH_FIRST_TAG_BITS), allowing
    /// arithmetic, bitwise, shift, inc/dec, and comparison ops to emit branchless C without
    /// tag checks, BigInt checks, or safepoint spills.
    private static func computeKnownNums(
        insts: [DecodedInst],
        nregs: Int,
        catchPcs: Set<Int>,
        initialKnownNums: RegSet = RegSet()
    ) -> [RegSet] {
        let count = insts.count
        if count == 0 { return [] }
        var pcToIdx: [Int: Int] = [:]
        pcToIdx.reserveCapacity(count)
        for i in 0..<count { pcToIdx[insts[i].pc] = i }

        var preds = Array(repeating: [Int](), count: count)
        var succs = Array(repeating: [Int](), count: count)
        for i in 0..<count {
            let ins = insts[i]
            switch ins.op {
            case UInt32(CH_OP_RET.rawValue), UInt32(CH_OP_THROW.rawValue):
                break
            case UInt32(CH_OP_JMP.rawValue):
                if let t = pcToIdx[ins.pc + 1 + ins.sbx] {
                    succs[i].append(t); preds[t].append(i)
                }
            case UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue):
                if i + 1 < count { succs[i].append(i + 1); preds[i + 1].append(i) }
                if let t = pcToIdx[ins.pc + 1 + ins.sbx] {
                    succs[i].append(t); preds[t].append(i)
                }
            default:
                if i + 1 < count { succs[i].append(i + 1); preds[i + 1].append(i) }
            }
        }

        // Reachability from entry and catch handlers
        var reachable = Array(repeating: false, count: count)
        var queue = [0]
        reachable[0] = true
        for cpc in catchPcs {
            if let ci = pcToIdx[cpc], !reachable[ci] {
                reachable[ci] = true; queue.append(ci)
            }
        }
        var head = 0
        while head < queue.count {
            let cur = queue[head]; head += 1
            for s in succs[cur] where !reachable[s] {
                reachable[s] = true; queue.append(s)
            }
        }

        let isCatch = Set(catchPcs.compactMap { pcToIdx[$0] })
        let allSet = RegSet.all(count: nregs)
        var knownIn = Array(repeating: allSet, count: count)
        var knownOut = Array(repeating: allSet, count: count)
        knownIn[0] = initialKnownNums
        for i in 0..<count where !reachable[i] || isCatch.contains(i) {
            knownIn[i] = RegSet()
        }

        @inline(__always)
        func transfer(_ ins: DecodedInst, _ inSet: RegSet) -> RegSet {
            var out = inSet
            let a = ins.a, b = ins.b, c = ins.c
            switch ins.op {
            case UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                 UInt32(CH_OP_USHR.rawValue):
                out.insert(a)
            case UInt32(CH_OP_MOVE.rawValue):
                if inSet.contains(b) { out.insert(a) } else { out.remove(a) }
            case UInt32(CH_OP_ADD.rawValue):
                if inSet.contains(b) && inSet.contains(c) { out.insert(a) } else { out.remove(a) }
            case UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
                 UInt32(CH_OP_DIV.rawValue), UInt32(CH_OP_MOD.rawValue),
                 UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
                 UInt32(CH_OP_BIT_XOR.rawValue), UInt32(CH_OP_SHL.rawValue),
                 UInt32(CH_OP_SHR.rawValue):
                // Mixing Number and BigInt always throws TypeError, so one KnownNum operand
                // guarantees any non-throwing result is a canonical Number.
                if inSet.contains(b) || inSet.contains(c) { out.insert(a) } else { out.remove(a) }
            case UInt32(CH_OP_NEG.rawValue), UInt32(CH_OP_BIT_NOT.rawValue):
                if inSet.contains(b) { out.insert(a) } else { out.remove(a) }
            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue):
                if inSet.contains(a) { out.insert(a) } else { out.remove(a) }
            case UInt32(CH_OP_NOP.rawValue), UInt32(CH_OP_JMP.rawValue),
                 UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue),
                 UInt32(CH_OP_ENTER_TRY.rawValue), UInt32(CH_OP_LEAVE_TRY.rawValue),
                 UInt32(CH_OP_SET_PROP.rawValue), UInt32(CH_OP_SET_ELEM.rawValue),
                 UInt32(CH_OP_ARRAY_PUSH.rawValue), UInt32(CH_OP_SET_CL_UPVAL.rawValue),
                 UInt32(CH_OP_STORE_CELL.rawValue), UInt32(CH_OP_SET_GLOBAL.rawValue),
                 UInt32(CH_OP_SET_PROTO.rawValue), UInt32(CH_OP_RET.rawValue),
                 UInt32(CH_OP_THROW.rawValue), UInt32(CH_OP_SWITCH_INT.rawValue),
                 UInt32(CH_OP_SWITCH_STR.rawValue):
                break
            default:
                out.remove(a)
            }
            return out
        }

        for i in 0..<count {
            knownOut[i] = reachable[i] ? transfer(insts[i], knownIn[i]) : RegSet()
        }

        var changed = true
        while changed {
            changed = false
            for i in 0..<count where reachable[i] {
                let inSet: RegSet
                if isCatch.contains(i) {
                    inSet = RegSet()
                } else if i == 0 {
                    var acc = initialKnownNums
                    for p in preds[0] where reachable[p] {
                        acc.formIntersection(knownOut[p])
                    }
                    inSet = acc
                } else {
                    var acc = allSet
                    var anyPred = false
                    for p in preds[i] where reachable[p] {
                        acc.formIntersection(knownOut[p])
                        anyPred = true
                    }
                    inSet = anyPred ? acc : RegSet()
                }
                let outSet = transfer(insts[i], inSet)
                if inSet != knownIn[i] || outSet != knownOut[i] {
                    knownIn[i] = inSet
                    knownOut[i] = outSet
                    changed = true
                }
            }
        }
        return knownIn
    }

    /// The loops of a function: from the target of each backward jump to the jump.
    private static func loopRanges(_ insts: [DecodedInst]) -> [ClosedRange<Int>] {
        insts.compactMap { ins in
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                let target = ins.pc + ins.len + ins.sbx
                return target <= ins.pc ? target...ins.pc : nil
            default:
                return nil
            }
        }
    }

    private static func selectHotScalarRegs(
        insts: [DecodedInst],
        liveness: LivenessInfo,
        nregs: Int,
        maxCount: Int
    ) -> RegSet {
        guard nregs > 0 && maxCount > 0 else { return RegSet() }
        let limit = min(nregs, 256)
        // Registers in the bodies of loops have a larger weight.
        let loopRanges = loopRanges(insts)
        var scores = [Int](repeating: 0, count: limit)
        for (i, ins) in insts.enumerated() {
            var weight = 1
            if loopRanges.contains(where: { $0.contains(ins.pc) }) { weight = 8 }
            liveness.uses[i].forEach { r in if r < limit { scores[r] += weight } }
            liveness.defs[i].forEach { r in if r < limit { scores[r] += weight } }
        }
        var ranked: [(reg: Int, score: Int)] = []
        ranked.reserveCapacity(limit)
        for r in 0..<limit where scores[r] >= 4 {
            ranked.append((r, scores[r]))
        }
        ranked.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.reg < rhs.reg
        }
        var result = RegSet()
        for entry in ranked.prefix(maxCount) {
            result.insert(entry.reg)
        }
        return result
    }

    /// Names of functions of `String.prototype` and `Array.prototype`. The receiver of such a call is seldom a plain object.
    private static let stringAndArrayMethods: Set<String> = [
        "at", "charAt", "charCodeAt", "codePointAt", "concat", "copyWithin", "endsWith", "every", "fill", "filter",
        "find", "findIndex", "findLast", "findLastIndex", "flat", "flatMap", "forEach", "includes", "indexOf", "join",
        "lastIndexOf", "localeCompare", "map", "match", "normalize", "padEnd", "padStart", "pop", "push", "reduce",
        "reduceRight", "repeat", "replace", "replaceAll", "reverse", "search", "shift", "slice", "some", "sort", "splice",
        "split", "startsWith", "substr", "substring", "toLowerCase", "toUpperCase", "trim", "trimEnd", "trimStart", "unshift",
    ]

    /// For each label that only forward jumps lead to, the `pc` of the first of these jumps. An instruction before
    /// this jump runs on all paths to the label. Handlers of exceptions and heads of loops are not in the result.
    private static func firstForwardJumps(_ insts: [DecodedInst], catchPcs: Set<Int>) -> [Int: Int] {
        var first: [Int: Int] = [:]
        var excluded = catchPcs
        for ins in insts {
            let targets: [Int]
            switch ins.op {
            case UInt32(CH_OP_JMP.rawValue), UInt32(CH_OP_JMP_FALSE.rawValue), UInt32(CH_OP_JMP_TRUE.rawValue):
                targets = [ins.pc + 1 + ins.sbx]
            default:
                targets = ins.switchTargets
            }
            for target in targets {
                if target <= ins.pc { excluded.insert(target) }
                if first[target] == nil { first[target] = ins.pc }
            }
        }
        return first.filter { !excluded.contains($0.key) }
    }

    /// Writes the registers in `mask` to the frame before a safepoint. `mask` must have only registers that are live
    /// at this place: the C variable of a dead register can hold a pointer from before a GC.
    // @ref LLP 0002#c-rooting-and-initialization -- a dead register in the frame is a stale GC root
    private static func spillCode(mask: RegSet, scalarRegs: RegSet, clearPropCache: Bool = false, mayBeSra: Set<Int> = [], extraRoot: String = "NULL", indent: String) -> String {
        let live = mask.intersection(scalarRegs)
        let bits = UInt32(truncatingIfNeeded: live.w0 & 0x7fff_ffff)
        var s = ""
        s += "\(indent)CH_CLEAR_OBJ_CACHES();\n"
        if clearPropCache { s += "\(indent)_propValidMask = 0u;\n" }
        s += "\(indent)CH_ENSURE_FRAME();\n"
        s += "\(indent)CH_SET_LIVE_MASK(\(bits)u);\n"
        live.forEach { r in s += "\(indent)fregs[\(r)] = r\(r);\n" }
        s += "\(indent)vm->fp = fp;\n"
        if !mayBeSra.isEmpty {
            let orExpr = mayBeSra.sorted().map { "_sraRef_\($0)" }.joined(separator: " | ")
            s += "\(indent)if (__builtin_expect((\(orExpr)) != 0u, 0)) {\n"
            s += "\(indent)    CH_SRA_MAT_SPILLED(\(mask.w0)ULL, \(extraRoot));\n"
            live.forEach { r in s += "\(indent)    r\(r) = fregs[\(r)];\n" }
            s += "\(indent)}\n"
        }
        return s
    }

    private static func reloadCode(mask: RegSet, scalarRegs: RegSet, indent: String) -> String {
        var s = "\(indent)cage = vm->cageBase;\n"
        s += "\(indent)_curClOff = fp->closure;\n"
        s += "\(indent)CH_RELOAD_THIS();\n"
        mask.intersection(scalarRegs).forEach { r in s += "\(indent)r\(r) = fregs[\(r)];\n" }
        return s
    }

    /// Leaves the function when `stVar` is not OK. The macro is different for each function: either each place has its own
    /// exit, or all places share one, because each more branch makes a large function slower to compile.
    private static func checkStatusCode(_ stVar: String, indent: String) -> String {
        "\(indent)if (__builtin_expect(\(stVar) != CH_DISPATCH_OK, 0)) CH_LEAVE(\(stVar));\n"
    }

    private struct SelfTcoInfo {
        let numParams: Int
        let nregs: Int
        let usesThis: Bool
        let isRegEntry: Bool
        let isProperTailCall: Bool
        let knownObjCandidates: [Int]
        let shapeViewGroupCount: Int
    }

    @discardableResult
    private static func emitCall(
        dst: Int,
        calleeReg: Int,
        argc: Int,
        methodAtom: UInt32?,
        icIdx: UInt32?,
        hasExplicitThis: Bool,
        nregs: Int,
        scalarRegs: RegSet,
        useCompactOps: Bool = false,
        isSlim: Bool = false,
        hasPropCache: Bool = false,
        isClosureReceiverHint: Bool = false,
        dstIsDead: Bool = false,
        knownNums: RegSet = RegSet(),
        spillMask: RegSet,
        reloadMidMask: RegSet,
        reloadEndMask: RegSet,
        liveOutMask: RegSet = RegSet(),
        curFnId: Int,
        callPc: Int,
        module: BytecodeModule? = nil,
        prefix: String,
        regEntryMask: [Bool] = [],
        reg6EntryMask: [Bool] = [],
        liveMaskSafe: [Bool] = [],
        unboxedSpecs: [Int: UnboxedNumSpec] = [:],
        inlineLeaves: [InlineLeafSpec],
        inlineLeavesById: [Int: InlineLeafSpec],
        directCandidates: [Int],
        globalHint: String? = nil,
        propNameHint: String? = nil,
        selfTco: SelfTcoInfo? = nil,
        sraPlan: SraFunctionPlan? = nil,
        sraModule: SraModuleInfo = .empty,
        mayBeSra: inout Set<Int>,
        usedInlineLeafIds: inout Set<Int>,
        usedSraLeafIds: inout Set<Int>,
        usedSraLayoutIds: inout Set<Int>,
        into out: inout String
    ) -> Bool {
        let argBase = hasExplicitThis ? (calleeReg + 2) : (calleeReg + 1)
        let methodName: String? = {
            if let atomId = methodAtom, let mod = module, Int(atomId) < mod.atoms.count {
                return mod.atoms[Int(atomId)]
            }
            return propNameHint
        }()
        // Speculative zero-frame, zero-spill unboxed TypeScript numeric call dispatch
        // (direct C `double` args/return, handles up to 8 params + nested helpers + Math.*).
        var matchingUnboxed: [UnboxedNumSpec] = []
        for cid in directCandidates {
            if let spec = unboxedSpecs[cid], spec.numParams == argc {
                matchingUnboxed.append(spec)
            }
        }
        if let mod = module, mod.functions.count <= 32, unboxedSpecs.count <= 16 {
            for id in unboxedSpecs.keys.sorted() {
                if let spec = unboxedSpecs[id], spec.numParams == argc,
                   !matchingUnboxed.contains(where: { $0.fnId == id }) {
                    matchingUnboxed.append(spec)
                }
            }
        }

        // Speculative zero-frame, zero-spill inline fast-leaf dispatch (global small-module list only
        // when no static callee hint narrows the callsite; targeted static-hint candidates otherwise).
        let unboxedIds = Set(matchingUnboxed.map { $0.fnId })

        var matchingLeaves: [InlineLeafSpec] = directCandidates.isEmpty
            ? inlineLeaves.filter { $0.numParams == argc && !unboxedIds.contains($0.fnId) }
            : []
        let isPolyHint = directCandidates.count > 1
        for cid in directCandidates {
            guard matchingLeaves.count < 5 else { break }
            if let spec = inlineLeavesById[cid],
               (spec.numParams == argc || (!isPolyHint && argc <= spec.numParams)),
               (!isPolyHint || spec.insts.count <= 96),
               !unboxedIds.contains(cid),
               !matchingLeaves.contains(where: { $0.fnId == cid }) {
                matchingLeaves.append(spec)
            }
        }
        // Arity-filtered direct devirtualization candidates (excluding simple non-bailing inlined leaves
        // to avoid duplicate codegen, while keeping direct fallbacks for nested/loop/write-log leaves).
        let simpleLeafIds = Set(matchingLeaves.filter { !$0.hasNestedCalls && !$0.hasBoundedLoop && !$0.usesWriteLog && !$0.hasColdBailout }.map { $0.fnId })
        let arityFilteredDirect: [Int] = {
            guard let mod = module else { return Array(directCandidates.prefix(2)) }
            let exact = directCandidates.filter { cid in
                cid < mod.functions.count && Int(mod.functions[cid].numParams) == argc && !simpleLeafIds.contains(cid)
            }
            let pool = exact.isEmpty
                ? (directCandidates.count <= 2 ? directCandidates.filter { !simpleLeafIds.contains($0) } : [])
                : exact
            return pool.count <= 4 ? pool : []
        }()
        let emitArrayPushFast = (argc == 1 && methodName == "push")
        let emitArrayPopFast = (argc == 0 && methodName == "pop")
        let emitArrayJoinFast = (argc <= 1 && methodName == "join")
        let emitArrayIndexOfFast = (argc == 1 && methodName == "indexOf")
        let emitArrayIncludesFast = (argc == 1 && methodName == "includes")
        let emitRegExpTestFast = (argc == 1 && methodName == "test")
        let emitRegExpExecFast = (argc == 1 && methodName == "exec")
        let emitStrReplaceFast = (argc == 2 && methodName == "replace")
        let emitStrCharCodeAtFast = (argc == 1 && methodName == "charCodeAt")
        let emitArrayIsArrayFast = (argc == 1 && methodName == "isArray")
        let emitRequireObjFast = (argc == 1 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_require_obj")
        let emitToPropKeyFast = (argc == 1 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_to_prop_key")
        let emitGetIterFast = (argc == 1 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_get_iter")
        let emitIterCloseFast = (argc == 1 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_iter_close")
        let emitObjRestFast = (argc == 2 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_obj_rest")
        let emitToNumericFast = (argc == 1 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_to_numeric")
        let emitToStrFast = (argc == 1 && !hasExplicitThis && methodAtom == nil && (globalHint == "__ch_to_str" || globalHint == "String"))
        let emitRegExpLitFast = (argc == 2 && !hasExplicitThis && methodAtom == nil && globalHint == "__ch_regexp")
        let emitMath1Fast: (kind: String, cFn: String)? = {
            guard argc == 1, let name = methodName else { return nil }
            switch name {
            case "sqrt":  return ("CH_NATIVE_FAST_MATH_SQRT", "sqrt")
            case "abs":   return ("CH_NATIVE_FAST_MATH_ABS", "fabs")
            case "floor": return ("CH_NATIVE_FAST_MATH_FLOOR", "floor")
            case "ceil":  return ("CH_NATIVE_FAST_MATH_CEIL", "ceil")
            case "trunc": return ("CH_NATIVE_FAST_MATH_TRUNC", "trunc")
            case "round": return ("CH_NATIVE_FAST_MATH_ROUND", "ch_js_math_round")
            case "sin":   return ("CH_NATIVE_FAST_MATH_SIN", "sin")
            case "cos":   return ("CH_NATIVE_FAST_MATH_COS", "cos")
            case "log":   return ("CH_NATIVE_FAST_MATH_LOG", "log")
            case "exp":   return ("CH_NATIVE_FAST_MATH_EXP", "exp")
            case "clz32": return ("CH_NATIVE_FAST_MATH_CLZ32", "ch_js_math_clz32")
            default:      return nil
            }
        }()
        // Two arguments, or up to four for `min` and `max`.
        let emitMath2Fast: (kind: String, cFn: String)? = {
            guard (2...4).contains(argc), let name = methodName else { return nil }
            switch name {
            case "min": return ("CH_NATIVE_FAST_MATH_MIN", "ch_js_math_min2")
            case "max": return ("CH_NATIVE_FAST_MATH_MAX", "ch_js_math_max2")
            case "pow" where argc == 2:   return ("CH_NATIVE_FAST_MATH_POW", "ch_js_math_pow")
            case "atan2" where argc == 2: return ("CH_NATIVE_FAST_MATH_ATAN2", "atan2")
            case "imul" where argc == 2:  return ("CH_NATIVE_FAST_MATH_IMUL", "ch_js_math_imul")
            default: return nil
            }
        }()
        let emitCollFast: String? = {
            guard let name = methodName else { return nil }
            switch (name, argc) {
            case ("get", 1): return "ch_aot_coll_get_fast"
            case ("has", 1): return "ch_aot_coll_has_fast"
            case ("set", 2): return "ch_aot_coll_set_fast"
            case ("add", 1): return "ch_aot_coll_add_fast"
            default:         return nil
            }
        }()
        let hasFastCallPath = !matchingUnboxed.isEmpty || !matchingLeaves.isEmpty || emitArrayPushFast || emitArrayPopFast || emitArrayJoinFast || emitArrayIndexOfFast || emitArrayIncludesFast || emitRegExpTestFast || emitRegExpExecFast || emitStrReplaceFast || emitStrCharCodeAtFast || emitArrayIsArrayFast || emitRequireObjFast || emitToPropKeyFast || emitGetIterFast || emitIterCloseFast || emitObjRestFast || emitToNumericFast || emitToStrFast || emitRegExpLitFast || emitMath1Fast != nil || emitMath2Fast != nil || emitCollFast != nil
        let argExpr = argc > 0 ? "&fregs[\(argBase)]" : "NULL"
        // A method without a candidate and without code of its own at this site: the shared helper finds
        // the method and calls it. Functions that run seldom use it for all methods, because it needs the
        // least code. Only `exec` and `replace` with an unused result need their own code.
        // @ref LLP 0003#calls-of-builtins-from-compiled-code -- the helper does the fuel accounting
        let discardsMatch = dstIsDead && (emitRegExpExecFast || emitStrReplaceFast)
        if let atomId = methodAtom, let ic = icIdx, selfTco == nil, !discardsMatch,
           useCompactOps || (!hasFastCallPath && arityFilteredDirect.isEmpty) {
            out += "    {\n"
            out += spillCode(mask: spillMask, scalarRegs: scalarRegs, clearPropCache: hasPropCache, mayBeSra: mayBeSra, indent: "        ")
            out += "        uint64_t _ret = CH_ETAG_UNDEFINED;\n"
            out += "        int32_t _st = ch_aot_call_method(vm, fp, r\(calleeReg), \(atomId)u, &ics[\(ic)], \(argExpr), CH_AOT_CALL_SHAPE(\(argc), \(nregs)), &_ret);\n"
            out += reloadCode(mask: reloadEndMask, scalarRegs: scalarRegs, indent: "        ")
            out += checkStatusCode("_st", indent: "        ")
            out += "        r\(dst) = _ret;\n"
            if let sp = sraPlan, sp.trackedRegSet.contains(dst), mayBeSra.contains(dst) {
                out += "        _sraRef_\(dst) = 0u;\n"
            }
            mayBeSra.remove(dst)
            out += "    }\n"
            return false
        }
        for spec in matchingLeaves {
            usedInlineLeafIds.insert(spec.fnId)
        }

        // The inline lookup of the method. On a miss the site calls `ch_aot_call_method`.
        let findMethod: String
        do {
            let lookup: String?
            switch methodName {
            case "push", "pop", "slice", "shift", "unshift", "indexOf", "includes", "join":
                lookup = "ch_aot_find_method_arr(cage, "
            case "replace", "split", "charCodeAt", "substring", "substr", "trim", "startsWith", "endsWith", "toLowerCase", "toUpperCase", "match":
                lookup = "ch_aot_find_method_str(vm, cage, "
            case "exec", "test", "get", "set", "has", "add", "delete", "hasOwnProperty":
                lookup = "ch_aot_find_method_native(cage, "
            default:
                lookup = emitMath1Fast != nil || emitMath2Fast != nil ? "ch_aot_find_method_math(cage, " : nil
            }
            let site = "vm->picEpoch, _thisVal, &ics[\(icIdx ?? 0)], &_callee)"
            if let lookup, isClosureReceiverHint {
                // A global variable can hold a class with a static method, but also an array, a Map, or `Math`.
                findMethod = "(ch_is_closure(_thisVal) ? ch_aot_get_fn_own_inline(cage, \(site) : \(lookup)\(site))"
            } else {
                findMethod = (lookup ?? (isClosureReceiverHint ? "ch_aot_find_method_fn(cage, " : "ch_aot_find_method(cage, ")) + site
            }
        }
        out += "    {\n"
        out += "        if (__builtin_expect(vm->hasFuelLimit != 0u, 0) && ch_aot_use_fuel(vm)) CH_LEAVE(CH_DISPATCH_BUDGET);\n"
        if let slot = sraPlan?.producerSlotAtPc[callPc], let sp = sraPlan {
            // Before reading `_callee`/`_clOff`, materialize any OTHER live register aliasing `slot`
            // so overwriting `_sraSlots[slot]` on hit cannot run a cold GC while `_clOff` is live.
            for tr in sp.trackedRegs where tr != dst && mayBeSra.contains(tr) && liveOutMask.contains(tr) {
                out += "        if (__builtin_expect(_sraRef_\(tr) == \(slot + 1)u, 0)) { CH_SRA_MAT_SLOT(\(spillMask.w0)ULL, \(slot)u, \(tr)u); }\n"
            }
        }
        // A method site has two calls that write the result, so it declares the variables here. The other sites
        // declare them just before the call: Clang inlines less when their address is taken in a larger scope.
        let resultVars = "        uint64_t _ret = CH_ETAG_UNDEFINED;\n        int32_t _st = CH_DISPATCH_OK;\n"
        if methodAtom != nil { out += resultVars }
        if let atomId = methodAtom, let ic = icIdx {
            out += "        uint64_t _thisVal = r\(calleeReg);\n"
            out += "        uint64_t _callee = CH_ETAG_UNDEFINED;\n"
            let sraThisTracked = mayBeSra.contains(calleeReg)
            if sraThisTracked {
                out += "        int _hit = 0;\n"
                out += "        if (__builtin_expect(_sraRef_\(calleeReg) != 0u, 1)) {\n"
                out += "            uint32_t _cs = (uint32_t)_sraRef_\(calleeReg) - 1u;\n"
                out += "            if (__builtin_expect(ch_aot_sra_resolve_method(vm, cage, vm->picEpoch, _sraSlots[_cs].epoch, _sraSlots[_cs].shape, r\(calleeReg), &ics[\(ic)], &_callee), 1)) {\n"
                out += "                _hit = 1;\n"
                out += "            } else {\n"
                out += "                CH_SRA_MAT_SLOT(\(spillMask.w0)ULL, _cs, \(calleeReg)u);\n"
                out += "                _thisVal = r\(calleeReg);\n"
                out += "                _hit = \(findMethod);\n"
                out += "            }\n"
                out += "        } else {\n"
                out += "            _hit = \(findMethod);\n"
                out += "        }\n"
            } else {
                out += "        int _hit = \(findMethod);\n"
            }
            out += "        if (__builtin_expect(!_hit, 0)) {\n"
            if sraThisTracked {
                out += "            if (__builtin_expect(_sraRef_\(calleeReg) != 0u, 0)) { CH_SRA_MAT_SLOT(\(spillMask.w0)ULL, _sraRef_\(calleeReg) - 1u, \(calleeReg)u); }\n"
            }
            out += spillCode(mask: spillMask, scalarRegs: scalarRegs, clearPropCache: hasPropCache, mayBeSra: mayBeSra, indent: "            ")
            out += "            _st = ch_aot_call_method(vm, fp, r\(calleeReg), \(atomId)u, &ics[\(ic)], \(argExpr), CH_AOT_CALL_COUNTED | CH_AOT_CALL_SHAPE(\(argc), \(nregs)), &_ret);\n"
            out += "            goto L_call_tail_\(callPc);\n"
            out += "        }\n"
        } else if hasExplicitThis {
            out += "        uint64_t _thisVal = r\(calleeReg + 1);\n"
            out += "        uint64_t _callee = r\(calleeReg);\n"
        } else {
            out += "        uint64_t _thisVal = CH_ETAG_UNDEFINED;\n"
            out += "        uint64_t _callee = r\(calleeReg);\n"
        }

        if let tco = selfTco {
            let depthCheck = tco.isProperTailCall ? "" : " && (vm->aotDepth + _tcoDepth) < CH_AOT_MAX_DEPTH"
            out += "        if (__builtin_expect(_callee == (CH_PTAG_CLOSURE | (uint64_t)_curClOff) && vm->debugFlags == 0\(depthCheck), 1)) {\n"
            if sraPlan != nil {
                out += "            CH_SRA_MAT_ALL(\(spillMask.w0)ULL);\n"
                if methodAtom != nil {
                    out += "            _thisVal = r\(calleeReg);\n"
                } else if hasExplicitThis {
                    out += "            _thisVal = r\(calleeReg + 1);\n"
                }
            }
            if !tco.isProperTailCall {
                out += "            _tcoDepth++;\n"
            }
            let copyN = min(argc, tco.numParams)
            for k in 0..<copyN {
                out += "            uint64_t _ta\(k) = r\(argBase + k);\n"
            }
            for k in 0..<copyN {
                out += "            r\(k) = _ta\(k);\n"
            }
            for k in copyN..<tco.nregs {
                out += "            r\(k) = CH_ETAG_UNDEFINED;\n"
            }
            if tco.usesThis {
                if tco.isRegEntry {
                    out += "            _curThisVal = _thisVal;\n"
                    out += "            if (_frameInit != 0) fp->thisVal = _thisVal;\n"
                } else {
                    out += "            fp->thisVal = _thisVal;\n"
                }
            }
            if hasPropCache {
                out += "            _propValidMask = 0u;\n"
            }
            for kr in tco.knownObjCandidates {
                out += "            _koOff_\(kr) = 0u;\n"
            }
            for sg in 0..<tco.shapeViewGroupCount {
                out += "            _svOff_\(sg) = 0u;\n"
            }
            out += "            goto L_tco_entry;\n"
            out += "        }\n"
        }

        if !matchingUnboxed.isEmpty {
            var argNumChecks = ["!vm->hasFuelLimit", "vm->debugFlags == 0", "ch_is_closure(_callee)"]
            for i in 0..<argc where !knownNums.contains(argBase + i) {
                argNumChecks.append("ch_is_number(r\(argBase + i))")
            }
            out += "        if (__builtin_expect(\(argNumChecks.joined(separator: " && ")), 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_callee);\n"
            out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _clOff, sizeof(_hdr));\n"
            out += "            uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
            for spec in matchingUnboxed {
                out += "            if (_hdr.extra == _baseFn + \(spec.fnId)u) {\n"
                let hasGuards = spec.hasGuards
                if hasGuards {
                    out += "                int _ubOk = 1;\n"
                    UnboxedNumOpt.emitTransitiveGuards(spec, baseFnExpr: "_baseFn", rootClosure: "_clOff", okVar: "_ubOk", indent: "                ", into: &out)
                    out += "                if (__builtin_expect(_ubOk, 1)) {\n"
                }
                let callIndent = hasGuards ? "                    " : "                "
                var args = (0..<argc).map { "ch_u64_to_f64(r\(argBase + $0))" }
                if spec.isCyclic {
                    out += "\(callIndent)int _ubOvf = 0;\n"
                    args.append("250")
                    args.append("&_ubOvf")
                    out += "\(callIndent)double _ubRet = \(prefix)_unboxed_\(spec.fnId)(\(args.joined(separator: ", ")));\n"
                    out += "\(callIndent)if (__builtin_expect(!_ubOvf, 1)) { r\(dst) = ch_f64_to_u64(_ubRet); goto L_call_done_\(callPc); }\n"
                } else {
                    out += "\(callIndent)r\(dst) = ch_f64_to_u64(\(prefix)_unboxed_\(spec.fnId)(\(args.joined(separator: ", "))));\n"
                    out += "\(callIndent)goto L_call_done_\(callPc);\n"
                }
                if hasGuards {
                    out += "                }\n"
                }
                out += "            }\n"
            }
            out += "        }\n"
        }
        var sraEmittedDoneJump = false
        let sraProdSlot = sraPlan?.producerSlotAtPc[callPc]
        let sraTracked = sraPlan?.trackedRegSet ?? []
        let thisRegIdx: Int? = methodAtom != nil ? calleeReg : (hasExplicitThis ? calleeReg + 1 : nil)
        let hasTrackedThis = thisRegIdx.map { mayBeSra.contains($0) } ?? false
        let trackedArgIdxs = (0..<argc).filter { mayBeSra.contains(argBase + $0) }
        if !matchingLeaves.isEmpty {
            out += "        if (__builtin_expect(ch_is_closure(_callee) && vm->debugFlags == 0, 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_callee);\n"
            out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _clOff, sizeof(_hdr));\n"
            out += "            if (__builtin_expect((_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && (_hdr.extra & CH_UNMAT_FN_BIT) == 0 && _hdr.extra < vm->numFuncs, 1)) {\n"
            out += "                uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
            out += "                uint32_t _localId = _hdr.extra - _baseFn;\n"
            out += "                uint64_t _inlRet = CH_ETAG_UNDEFINED;\n"
            for (li, spec) in matchingLeaves.enumerated() {
                let clearPc = (hasPropCache && spec.mutatesExisting) ? "_propValidMask = 0u; " : ""
                let kw = li == 0 ? "if" : "else if"
                let sraSpec = sraPlan != nil ? sraModule.leavesById[spec.fnId] : nil
                let wantSraOut = (sraProdSlot != nil && sraSpec?.canProduceSra == true)
                let hasSraInput = (hasTrackedThis && sraSpec?.canAcceptSraThis == true) ||
                                  trackedArgIdxs.contains(where: { sraSpec?.inputLayouts[$0] != nil })
                if let sra = sraSpec, (wantSraOut || hasSraInput) {
                    usedSraLeafIds.insert(spec.fnId)
                    if wantSraOut, let lay = sra.producedLayout {
                        usedSraLayoutIds.insert(lay.layoutId)
                    }
                    // Verify no non-SRA-capable tracked input is currently virtualized!
                    var guardParts: [String] = []
                    if hasTrackedThis && !sra.canAcceptSraThis, let trIdx = thisRegIdx {
                        guardParts.append("_sraRef_\(trIdx) == 0u")
                    }
                    for p in trackedArgIdxs where sra.inputLayouts[p] == nil {
                        guardParts.append("_sraRef_\(argBase + p) == 0u")
                    }
                    var callArgs = "vm, cage, &vm->funcs[_hdr.extra], _clOff, _thisVal"
                    for i in 0..<spec.numParams {
                        callArgs += i < argc ? ", r\(argBase + i)" : ", CH_ETAG_UNDEFINED"
                    }
                    if sra.canAcceptSraThis {
                        if hasTrackedThis, let trIdx = thisRegIdx {
                            callArgs += ", (_sraRef_\(trIdx) != 0u ? &_sraSlots[_sraRef_\(trIdx) - 1u] : NULL)"
                        } else {
                            callArgs += ", NULL"
                        }
                    }
                    for p in 0..<spec.numParams where sra.inputLayouts[p] != nil {
                        if p < argc && mayBeSra.contains(argBase + p) {
                            callArgs += ", (_sraRef_\(argBase + p) != 0u ? &_sraSlots[_sraRef_\(argBase + p) - 1u] : NULL)"
                        } else {
                            callArgs += ", NULL"
                        }
                    }
                    out += "                \(kw) (_localId == \(spec.fnId)u) {\n"
                    if wantSraOut, let slot = sraProdSlot {
                        let guardPrefix = guardParts.isEmpty ? "" : "\(guardParts.joined(separator: " && ")) && "
                        out += "                    ChSraTuple _sraTmp;\n"
                        out += "                    if (__builtin_expect(\(guardPrefix)\(prefix)_sra_\(spec.fnId)(\(callArgs), 1, &_inlRet, &_sraTmp), 1)) {\n"
                        if let sp = sraPlan {
                            for tr in sp.trackedRegs where tr != dst && mayBeSra.contains(tr) && !liveOutMask.contains(tr) {
                                out += "                        if (_sraRef_\(tr) == \(slot + 1)u) _sraRef_\(tr) = 0u;\n"
                            }
                        }
                        out += "                        \(clearPc)_sraSlots[\(slot)] = _sraTmp;\n"
                        out += "                        r\(dst) = _sraTmp.ctor;\n"
                        out += "                        _sraRef_\(dst) = \(slot + 1)u;\n"
                        out += "                        goto L_call_done_sra_\(callPc);\n"
                        out += "                    }\n"
                        sraEmittedDoneJump = true
                    } else {
                        let outTail = sra.canProduceSra ? ", 0, &_inlRet, NULL" : ", &_inlRet"
                        let guardPrefix = guardParts.isEmpty ? "" : "\(guardParts.joined(separator: " && ")) && "
                        out += "                    if (__builtin_expect(\(guardPrefix)\(prefix)_sra_\(spec.fnId)(\(callArgs)\(outTail)), 1)) { \(clearPc)r\(dst) = _inlRet; goto L_call_done_\(callPc); }\n"
                    }
                    out += "                }\n"
                } else {
                    var argStr = "vm, cage, &vm->funcs[_hdr.extra], _clOff, _thisVal"
                    for i in 0..<spec.numParams {
                        argStr += i < argc ? ", r\(argBase + i)" : ", CH_ETAG_UNDEFINED"
                    }
                    argStr += ", &_inlRet"
                    var guardParts: [String] = []
                    if hasTrackedThis, let trIdx = thisRegIdx { guardParts.append("_sraRef_\(trIdx) == 0u") }
                    for p in trackedArgIdxs { guardParts.append("_sraRef_\(argBase + p) == 0u") }
                    let guardPrefix = guardParts.isEmpty ? "" : "\(guardParts.joined(separator: " && ")) && "
                    out += "                \(kw) (_localId == \(spec.fnId)u) {\n"
                    out += "                    if (__builtin_expect(\(guardPrefix)\(prefix)_inl_\(spec.fnId)(\(argStr)), 1)) { \(clearPc)r\(dst) = _inlRet; goto L_call_done_\(callPc); }\n"
                    out += "                }\n"
                }
            }
            out += "            }\n"
            out += "        }\n"
        }
        // If any SRA-tracked receiver or arg missed the fast SRA leaf path above, materialize it now
        // before downstream native fast paths or `spillCode` / `ch_aot_call_generic`!
        if sraPlan != nil {
            let callExtraRoot = methodAtom != nil ? "&_callee" : "NULL"
            if hasTrackedThis, let trIdx = thisRegIdx {
                out += "        if (__builtin_expect(_sraRef_\(trIdx) != 0u, 0)) { CH_SRA_MAT_SLOT_R(\(spillMask.w0)ULL, _sraRef_\(trIdx) - 1u, \(trIdx)u, \(callExtraRoot)); _thisVal = r\(trIdx); }\n"
            }
            for p in trackedArgIdxs {
                out += "        if (__builtin_expect(_sraRef_\(argBase + p) != 0u, 0)) { CH_SRA_MAT_SLOT_R(\(spillMask.w0)ULL, _sraRef_\(argBase + p) - 1u, \(argBase + p)u, \(callExtraRoot));"
                if let trIdx = thisRegIdx { out += " _thisVal = r\(trIdx);" }
                if methodAtom == nil { out += " _callee = r\(calleeReg);" }
                out += " }\n"
            }
        }
        if emitArrayPushFast {
            out += "        if (__builtin_expect(ch_is_object(_callee), 0)) {\n"
            out += "            uint64_t _pushRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (ch_try_array_push_1_fast(vm, cage, _callee, _thisVal, r\(argBase), &_pushRet)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _pushRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitArrayPopFast {
            out += "        if (__builtin_expect(ch_is_object(_callee), 1)) {\n"
            out += "            uint64_t _popRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_try_array_pop_0_fast(cage, _callee, _thisVal, &_popRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _popRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitStrCharCodeAtFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_STR_CHAR_CODE_AT), 1)) {\n"
            out += "            uint64_t _ccRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_aot_str_char_code_at_fast(cage, _thisVal, r\(argBase), &_ccRet), 1)) {\n"
            out += "                r\(dst) = _ccRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitArrayIsArrayFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_ARRAY_IS_ARRAY), 1)) {\n"
            out += "            uint64_t _iaRet = CH_ETAG_FALSE;\n"
            out += "            if (__builtin_expect(ch_aot_array_is_array_fast(vm, cage, r\(argBase), &_iaRet), 1)) {\n"
            out += "                r\(dst) = _iaRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitRequireObjFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_REQUIRE_OBJ) && r\(argBase) != CH_ETAG_UNDEFINED && r\(argBase) != CH_ETAG_NULL, 1)) {\n"
            out += "            r\(dst) = r\(argBase); goto L_call_done_\(callPc);\n"
            out += "        }\n"
        }
        if emitToPropKeyFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_TO_PROP_KEY), 1)) {\n"
            out += "            uint64_t _pkv = r\(argBase);\n"
            out += "            if (__builtin_expect(ch_is_string(_pkv), 1)) { r\(dst) = _pkv; goto L_call_done_\(callPc); }\n"
            out += "            if (__builtin_expect(ch_is_number(_pkv), 1)) {\n"
            out += "                uint32_t _pkIdx;\n"
            out += "                if (__builtin_expect(ch_aot_array_index(ch_u64_to_f64(_pkv), &_pkIdx), 1)) {\n"
            out += "                    r\(dst) = _pkv; goto L_call_done_\(callPc);\n"
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitGetIterFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_GET_ITER), 1)) {\n"
            out += "            uint64_t _giRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_aot_get_array_iter(vm, r\(argBase), &_giRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _giRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitIterCloseFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_ITER_CLOSE) && ch_aot_array_iter_close(vm, r\(argBase)), 1)) {\n"
            if hasPropCache { out += "            _propValidMask = 0u;\n" }
            out += "            r\(dst) = CH_ETAG_UNDEFINED; goto L_call_done_\(callPc);\n"
            out += "        }\n"
        }
        if emitObjRestFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_OBJ_REST), 1)) {\n"
            out += "            uint64_t _orRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_obj_rest_fast(vm, r\(argBase), r\(argBase + 1), &_orRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _orRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitToNumericFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_TO_NUMERIC), 1)) {\n"
            out += "            double _tn = 0.0;\n"
            out += "            if (__builtin_expect(ch_try_prim_to_number(r\(argBase), &_tn), 1)) {\n"
            out += "                r\(dst) = ch_f64_to_u64(_tn); goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitToStrFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_TO_STRING), 1)) {\n"
            out += "            uint64_t _tsRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_aot_to_string_fast(vm, r\(argBase), &_tsRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _tsRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitRegExpLitFast {
            out += "        if (__builtin_expect(!vm->hasFuelLimit && ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_REGEXP_LITERAL), 1)) {\n"
            out += "            uint64_t _rlRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_aot_regexp_literal_fast(vm, r\(argBase), r\(argBase + 1), &_rlRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _rlRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if let m1 = emitMath1Fast {
            let numCond = knownNums.contains(argBase) ? "" : " && ch_is_number(r\(argBase))"
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, \(m1.kind))\(numCond), 1)) {\n"
            out += "            r\(dst) = ch_f64_to_u64(\(m1.cFn)(ch_u64_to_f64(r\(argBase))));\n"
            out += "            goto L_call_done_\(callPc);\n"
            out += "        }\n"
        }
        if let m2 = emitMath2Fast {
            var cond = "ch_is_native_fast_kind(cage, _callee, \(m2.kind))"
            var value = "ch_u64_to_f64(r\(argBase))"
            for arg in argBase..<argBase + argc {
                if !knownNums.contains(arg) { cond += " && ch_is_number(r\(arg))" }
                if arg > argBase { value = "\(m2.cFn)(\(value), ch_u64_to_f64(r\(arg)))" }
            }
            out += "        if (__builtin_expect(\(cond), 1)) {\n"
            out += "            r\(dst) = ch_f64_to_u64(\(value));\n"
            out += "            goto L_call_done_\(callPc);\n"
            out += "        }\n"
        }
        if emitArrayJoinFast {
            out += "        if (__builtin_expect(!vm->hasFuelLimit && vm->gcStress == 0 && ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_ARRAY_JOIN), 1)) {\n"
            out += "            uint64_t _joinRet = CH_ETAG_UNDEFINED;\n"
            if argc == 1 {
                out += "            uint64_t _joinArg = r\(argBase);\n"
                out += "            if (__builtin_expect(ch_aot_array_join_fast(vm, _thisVal, &_joinArg, 1u, &_joinRet), 1)) {\n"
            } else {
                out += "            if (__builtin_expect(ch_aot_array_join_fast(vm, _thisVal, NULL, 0u, &_joinRet), 1)) {\n"
            }
            out += "                r\(dst) = _joinRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitArrayIndexOfFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_ARRAY_INDEX_OF), 1)) {\n"
            out += "            uint64_t _ioRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_aot_array_index_of_fast(vm, _thisVal, r\(argBase), &_ioRet), 1)) {\n"
            out += "                r\(dst) = _ioRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitArrayIncludesFast {
            out += "        if (__builtin_expect(ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_ARRAY_INCLUDES), 1)) {\n"
            out += "            uint64_t _incRet = CH_ETAG_FALSE;\n"
            out += "            if (__builtin_expect(ch_aot_array_includes_fast(vm, _thisVal, r\(argBase), &_incRet), 1)) {\n"
            out += "                r\(dst) = _incRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitRegExpTestFast {
            out += "        if (__builtin_expect(!vm->hasFuelLimit && ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_REGEXP_TEST), 1)) {\n"
            out += "            uint64_t _rtRet = CH_ETAG_FALSE;\n"
            out += "            if (__builtin_expect(ch_aot_regexp_test_fast(vm, _thisVal, r\(argBase), &_rtRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _rtRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitRegExpExecFast {
            let discardFlag = dstIsDead ? "1" : "0"
            out += "        if (__builtin_expect(!vm->hasFuelLimit && ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_REGEXP_EXEC), 1)) {\n"
            out += "            uint64_t _reRet = CH_ETAG_NULL;\n"
            out += "            if (__builtin_expect(ch_aot_regexp_exec_fast(vm, _thisVal, r\(argBase), \(discardFlag), &_reRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _reRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if emitStrReplaceFast {
            let discardFlag = dstIsDead ? "1" : "0"
            out += "        if (__builtin_expect(!vm->hasFuelLimit && ch_is_native_fast_kind(cage, _callee, CH_NATIVE_FAST_STR_REPLACE), 1)) {\n"
            out += "            uint64_t _srRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(ch_aot_str_replace_fast(vm, _thisVal, r\(argBase), r\(argBase + 1), \(discardFlag), &_srRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _srRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }
        if let collFn = emitCollFast {
            let collArgs = argc == 2 ? "r\(argBase), r\(argBase + 1)" : "r\(argBase)"
            out += "        if (__builtin_expect(ch_is_object(_callee), 1)) {\n"
            out += "            uint64_t _collRet = CH_ETAG_UNDEFINED;\n"
            out += "            if (__builtin_expect(\(collFn)(vm, cage, _callee, _thisVal, \(collArgs), &_collRet), 1)) {\n"
            if hasPropCache { out += "                _propValidMask = 0u;\n" }
            out += "                r\(dst) = _collRet; goto L_call_done_\(callPc);\n"
            out += "            }\n"
            out += "        }\n"
        }

        // Without a known callee, only small modules get the inline call of a closure. In a large bundle
        // the size of the code costs more than the inline call saves.
        let isSmallModule = (module?.functions.count ?? 0) <= 64
        let useGenericCall = useCompactOps || (arityFilteredDirect.isEmpty && (hasFastCallPath || !isSmallModule))
        let hasRegDirect = arityFilteredDirect.contains { $0 < regEntryMask.count && regEntryMask[$0] }
        let useRegCallFast = !useGenericCall && argc <= 4 && hasRegDirect
        let reg6Directs = arityFilteredDirect.filter { $0 < reg6EntryMask.count && reg6EntryMask[$0] }
        let useReg6CallFast = !useRegCallFast && !useGenericCall && argc <= 6 && !reg6Directs.isEmpty
        let allDirectNoArgs: Bool = {
            guard !useRegCallFast && !useReg6CallFast,
                  !useGenericCall,
                  !arityFilteredDirect.isEmpty,
                  let mod = module else { return false }
            return arityFilteredDirect.allSatisfy { cid in
                cid < mod.functions.count && !functionUsesArguments(mod.functions[cid])
            }
        }()
        func emitExtraArgSpill(_ indent: String) {
            var argMask = reloadEndMask.intersection(scalarRegs)
            for i in 0..<argc {
                let r = argBase + i
                if scalarRegs.contains(r) && !reloadEndMask.contains(r) {
                    out += "\(indent)fregs[\(r)] = r\(r);\n"
                    argMask.insert(r)
                }
            }
            if argc > 0 {
                out += "\(indent)CH_SET_LIVE_MASK(\(UInt32(truncatingIfNeeded: argMask.w0 & 0x7fff_ffff))u);\n"
            }
        }
        let callExtraRoot = methodAtom != nil ? "&_callee" : "NULL"
        if (useRegCallFast || useReg6CallFast || allDirectNoArgs) && mayBeSra.isEmpty {
            // Only spill registers live after the call; dead argument registers travel in CPU registers
            // and are spilled lazily only on fallback paths that may read fp->argPtr.
            out += spillCode(mask: reloadEndMask, scalarRegs: scalarRegs, clearPropCache: hasPropCache, mayBeSra: mayBeSra, extraRoot: callExtraRoot, indent: "        ")
        } else {
            out += spillCode(mask: spillMask, scalarRegs: scalarRegs, clearPropCache: hasPropCache, mayBeSra: mayBeSra, extraRoot: callExtraRoot, indent: "        ")
            if !mayBeSra.isEmpty {
                if methodAtom == nil { out += "        _callee = r\(calleeReg);\n" }
                if let trIdx = thisRegIdx { out += "        _thisVal = r\(trIdx);\n" }
            }
        }
        if methodAtom == nil { out += resultVars }
        if useGenericCall {
            out += "        _st = ch_aot_call_generic(vm, fp, \(nregs)u, _callee, _thisVal, \(argExpr), \(argc)u, &_ret);\n"
        } else if useRegCallFast {
            let regArgList = (0..<4).map { $0 < argc ? "r\(argBase + $0)" : "CH_ETAG_UNDEFINED" }.joined(separator: ", ")
            out += "        int _fastCall = 0;\n"
            out += "        if (__builtin_expect(ch_is_closure(_callee) && vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_callee);\n"
            out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _clOff, sizeof(_hdr));\n"
            out += "            uint32_t _calleeFnId = _hdr.extra;\n"
            out += "            ChFuncMeta *_cfm;\n"
            out += "            ChCallFrame *_nxt = fp + 1;\n"
            out += "            uint64_t *_newRegs = fregs + \(nregs);\n"
            // @ref LLP 0004#code-size-of-large-modules -- a slim call has only the path of the expected function
            if arityFilteredDirect.count == 1,
               let cid = arityFilteredDirect.first,
               cid < regEntryMask.count, regEntryMask[cid],
               let mod = module, cid < mod.functions.count {
                let cRegs = Int(mod.functions[cid].numRegs)
                out += "            ChAotRegFn _rfn;\n"
                out += "            uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
                out += "            if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u && (_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _nxt < vm->frameEnd && _newRegs + \(cRegs)u <= vm->regEnd, 1)) {\n"
                out += "                _fastCall = 1;\n"
                out += "                ChAotRegRet _rr = \(prefix)_reg_\(cid)(vm, _newRegs, ((uint64_t)_calleeFnId << 32) | (uint64_t)_clOff, _thisVal, \(regArgList));\n"
                out += "                _st = _rr.status; _ret = _rr.val;\n"
                if !isSlim {
                    out += "            } else if (__builtin_expect((_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && _calleeFnId < vm->numFuncs && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _nxt < vm->frameEnd && _newRegs + _cfm->numRegs <= vm->regEnd, 1)) {\n"
                    out += "                if ((_rfn = (vm->funcAotRegFns != NULL ? vm->funcAotRegFns[_calleeFnId] : NULL)) != NULL) {\n"
                    out += "                    _fastCall = 1;\n"
                    out += "                    ChAotRegRet _rr = _rfn(vm, _newRegs, ((uint64_t)_calleeFnId << 32) | (uint64_t)_clOff, _thisVal, \(regArgList));\n"
                    out += "                    _st = _rr.status; _ret = _rr.val;\n"
                    out += "                } else if (_cfm->aotFn != NULL) {\n"
                    out += "                    _fastCall = 1;\n"
                    emitExtraArgSpill("                    ")
                    for i in 0..<argc {
                        out += "                    if (\(i)u < _cfm->numRegs) _newRegs[\(i)] = r\(argBase + i);\n"
                    }
                    out += "                    if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
                    out += "                    _nxt->regs = _newRegs; _nxt->argPtr = \(argExpr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
                    out += "                    _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = 0u; _nxt->savedIp = NULL;\n"
                    out += "                    vm->fp = _nxt; vm->aotDepth++;\n"
                    out += "                    _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
                    out += "                    vm->aotDepth--; vm->fp = fp;\n"
                    out += "                }\n"
                }
                out += "            }\n"
            } else {
                let regDirects = arityFilteredDirect.filter { $0 < regEntryMask.count && regEntryMask[$0] }
                let fnDirects = arityFilteredDirect.filter { $0 >= regEntryMask.count || !regEntryMask[$0] }
                out += "            if (__builtin_expect((_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && _calleeFnId < vm->numFuncs && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _nxt < vm->frameEnd && _newRegs + _cfm->numRegs <= vm->regEnd, 1)) {\n"
                if !regDirects.isEmpty {
                    out += "                uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
                    out += "                ChAotRegRet _rr;\n"
                    for (ci, cid) in regDirects.enumerated() {
                        let kw = ci == 0 ? "if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u, 1))" : "else if (_calleeFnId == _baseFn + \(cid)u)"
                        out += "                \(kw) { _fastCall = 1; _rr = \(prefix)_reg_\(cid)(vm, _newRegs, ((uint64_t)_calleeFnId << 32) | (uint64_t)_clOff, _thisVal, \(regArgList)); _st = _rr.status; _ret = _rr.val; }\n"
                    }
                    out += "                else {\n"
                    out += "                    ChAotRegFn _rfn = vm->funcAotRegFns != NULL ? vm->funcAotRegFns[_calleeFnId] : NULL;\n"
                    out += "                    if (_rfn != NULL) {\n"
                    out += "                        _fastCall = 1;\n"
                    out += "                        _rr = _rfn(vm, _newRegs, ((uint64_t)_calleeFnId << 32) | (uint64_t)_clOff, _thisVal, \(regArgList));\n"
                    out += "                        _st = _rr.status; _ret = _rr.val;\n"
                    out += "                    } else if (_cfm->aotFn != NULL) {\n"
                    out += "                        _fastCall = 1;\n"
                    emitExtraArgSpill("                        ")
                    for i in 0..<argc {
                        out += "                        if (\(i)u < _cfm->numRegs) _newRegs[\(i)] = r\(argBase + i);\n"
                    }
                    out += "                        if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
                    out += "                        _nxt->regs = _newRegs; _nxt->argPtr = \(argExpr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
                    out += "                        _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = 0u; _nxt->savedIp = NULL;\n"
                    out += "                        vm->fp = _nxt; vm->aotDepth++;\n"
                    if !fnDirects.isEmpty {
                        for (ci, cid) in fnDirects.enumerated() {
                            let kw = ci == 0 ? "if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u, 1))" : "else if (_calleeFnId == _baseFn + \(cid)u)"
                            out += "                        \(kw) { _st = \(prefix)_fn_\(cid)(vm, _nxt, &_ret); }\n"
                        }
                        out += "                        else { _st = _cfm->aotFn(vm, _nxt, &_ret); }\n"
                    } else {
                        out += "                        _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
                    }
                    out += "                        vm->aotDepth--; vm->fp = fp;\n"
                    out += "                    }\n"
                    out += "                }\n"
                } else {
                    out += "                ChAotRegFn _rfn = vm->funcAotRegFns != NULL ? vm->funcAotRegFns[_calleeFnId] : NULL;\n"
                    out += "                if (_rfn != NULL) {\n"
                    out += "                    _fastCall = 1;\n"
                    out += "                    ChAotRegRet _rr = _rfn(vm, _newRegs, ((uint64_t)_calleeFnId << 32) | (uint64_t)_clOff, _thisVal, \(regArgList));\n"
                    out += "                    _st = _rr.status; _ret = _rr.val;\n"
                    out += "                } else if (_cfm->aotFn != NULL) {\n"
                    out += "                    _fastCall = 1;\n"
                    emitExtraArgSpill("                    ")
                    for i in 0..<argc {
                        out += "                    if (\(i)u < _cfm->numRegs) _newRegs[\(i)] = r\(argBase + i);\n"
                    }
                    out += "                    if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
                    out += "                    _nxt->regs = _newRegs; _nxt->argPtr = \(argExpr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
                    out += "                    _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = 0u; _nxt->savedIp = NULL;\n"
                    out += "                    vm->fp = _nxt; vm->aotDepth++;\n"
                    if !fnDirects.isEmpty {
                        out += "                    uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
                        for (ci, cid) in fnDirects.enumerated() {
                            let kw = ci == 0 ? "if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u, 1))" : "else if (_calleeFnId == _baseFn + \(cid)u)"
                            out += "                    \(kw) { _st = \(prefix)_fn_\(cid)(vm, _nxt, &_ret); }\n"
                        }
                        out += "                    else { _st = _cfm->aotFn(vm, _nxt, &_ret); }\n"
                    } else {
                        out += "                    _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
                    }
                    out += "                    vm->aotDepth--; vm->fp = fp;\n"
                    out += "                }\n"
                }
                out += "            }\n"
            }
            out += "        }\n"
            out += "        if (__builtin_expect(!_fastCall, 0)) {\n"
            emitExtraArgSpill("            ")
            out += "            _st = ch_aot_call_generic(vm, fp, \(nregs)u, _callee, _thisVal, \(argExpr), \(argc)u, &_ret);\n"
            out += "        }\n"
        } else if useReg6CallFast {
            let reg6ArgList = (0..<6).map { $0 < argc ? "r\(argBase + $0)" : "CH_ETAG_UNDEFINED" }.joined(separator: ", ")
            out += "        int _fastCall = 0;\n"
            out += "        if (__builtin_expect(ch_is_closure(_callee) && vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_callee);\n"
            out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _clOff, sizeof(_hdr));\n"
            out += "            uint32_t _calleeFnId = _hdr.extra;\n"
            out += "            ChFuncMeta *_cfm;\n"
            out += "            ChCallFrame *_nxt = fp + 1;\n"
            out += "            uint64_t *_newRegs = fregs + \(nregs);\n"
            out += "            if (__builtin_expect((_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && _calleeFnId < vm->numFuncs && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _nxt < vm->frameEnd && _newRegs + _cfm->numRegs <= vm->regEnd, 1)) {\n"
            out += "                uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
            for (ci, cid) in reg6Directs.enumerated() {
                let kw = ci == 0 ? "if" : "else if"
                let cond = (ci == 0 && reg6Directs.count == 1)
                    ? "__builtin_expect(_calleeFnId == _baseFn + \(cid)u, 1)"
                    : "_calleeFnId == _baseFn + \(cid)u"
                out += "                \(kw) (\(cond)) {\n"
                out += "                    _fastCall = 1;\n"
                out += "                    ChAotRegRet _rr = \(prefix)_reg6_\(cid)(vm, _newRegs, ((uint64_t)_calleeFnId << 32) | (uint64_t)_clOff, _thisVal, \(reg6ArgList));\n"
                out += "                    _st = _rr.status; _ret = _rr.val;\n"
                out += "                }\n"
            }
            out += "                else if (_cfm->aotFn != NULL) {\n"
            out += "                    _fastCall = 1;\n"
            emitExtraArgSpill("                    ")
            for i in 0..<argc {
                out += "                    if (\(i)u < _cfm->numRegs) _newRegs[\(i)] = r\(argBase + i);\n"
            }
            out += "                    if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
            out += "                    _nxt->regs = _newRegs; _nxt->argPtr = \(argExpr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
            out += "                    _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = 0u; _nxt->savedIp = NULL;\n"
            out += "                    vm->fp = _nxt; vm->aotDepth++;\n"
            out += "                    _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
            out += "                    vm->aotDepth--; vm->fp = fp;\n"
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
            out += "        if (__builtin_expect(!_fastCall, 0)) {\n"
            emitExtraArgSpill("            ")
            out += "            _st = ch_aot_call_generic(vm, fp, \(nregs)u, _callee, _thisVal, \(argExpr), \(argc)u, &_ret);\n"
            out += "        }\n"
        } else {
            out += "        int _fastCall = 0;\n"
            out += "        if (__builtin_expect(ch_is_closure(_callee) && vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_callee);\n"
            out += "            ChCellHeader _hdr; memcpy(&_hdr, cage + _clOff, sizeof(_hdr));\n"
            out += "            uint32_t _calleeFnId = _hdr.extra;\n"
            out += "            ChFuncMeta *_cfm;\n"
            out += "            ChCallFrame *_nxt = fp + 1;\n"
            out += "            uint64_t *_newRegs = fregs + \(nregs);\n"
            if arityFilteredDirect.count == 1, let cid = arityFilteredDirect.first, let mod = module, cid < mod.functions.count {
                let cRegs = Int(mod.functions[cid].numRegs)
                let cParams = Int(mod.functions[cid].numParams)
                let cLiveMask = cid < liveMaskSafe.count && liveMaskSafe[cid]
                out += "            uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
                out += "            if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u && (_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _nxt < vm->frameEnd && _newRegs + \(cRegs)u <= vm->regEnd, 1)) {\n"
                out += "                _fastCall = 1;\n"
                for i in 0..<min(argc, cRegs) {
                    out += "                _newRegs[\(i)] = r\(argBase + i);\n"
                }
                if cLiveMask {
                    let fillEnd = min(cParams, cRegs)
                    if fillEnd > argc {
                        for i in argc..<fillEnd {
                            out += "                _newRegs[\(i)] = CH_ETAG_UNDEFINED;\n"
                        }
                    }
                } else if cRegs > argc {
                    out += "                ch_fill_undefined_regs(_newRegs + \(argc)u, \(cRegs - argc)u);\n"
                }
                let directArgPtr = allDirectNoArgs ? "NULL" : argExpr
                let directPad = cLiveMask ? "CH_FRAME_LIVE_MASK_FLAG" : "0u"
                out += "                _nxt->regs = _newRegs; _nxt->argPtr = \(directArgPtr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
                out += "                _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = \(directPad); _nxt->savedIp = NULL;\n"
                out += "                vm->fp = _nxt; vm->aotDepth++;\n"
                out += "                _st = \(prefix)_fn_\(cid)(vm, _nxt, &_ret);\n"
                out += "                vm->aotDepth--; vm->fp = fp;\n"
                if !isSlim {
                    out += "            } else if (__builtin_expect((_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && _calleeFnId < vm->numFuncs && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _cfm->aotFn != NULL && _nxt < vm->frameEnd && _newRegs + _cfm->numRegs <= vm->regEnd, 1)) {\n"
                    out += "                _fastCall = 1;\n"
                    if allDirectNoArgs { emitExtraArgSpill("                ") }
                    for i in 0..<argc {
                        out += "                if (\(i)u < _cfm->numRegs) _newRegs[\(i)] = r\(argBase + i);\n"
                    }
                    out += "                if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
                    out += "                _nxt->regs = _newRegs; _nxt->argPtr = \(argExpr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
                    out += "                _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = 0u; _nxt->savedIp = NULL;\n"
                    out += "                vm->fp = _nxt; vm->aotDepth++;\n"
                    out += "                _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
                    out += "                vm->aotDepth--; vm->fp = fp;\n"
                }
                out += "            }\n"
            } else {
                let allDirectLiveMask: Bool = {
                    guard !arityFilteredDirect.isEmpty, let mod = module else { return false }
                    return arityFilteredDirect.allSatisfy { cid in
                        cid < liveMaskSafe.count && liveMaskSafe[cid] &&
                        cid < mod.functions.count && argc >= Int(mod.functions[cid].numParams)
                    }
                }()
                out += "            if (__builtin_expect((_hdr.flags & CH_FLAG_CLASS_CTOR) == 0 && _calleeFnId < vm->numFuncs && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && _cfm->aotFn != NULL && _nxt < vm->frameEnd && _newRegs + _cfm->numRegs <= vm->regEnd, 1)) {\n"
                out += "                _fastCall = 1;\n"
                for i in 0..<argc {
                    out += "                if (\(i)u < _cfm->numRegs) _newRegs[\(i)] = r\(argBase + i);\n"
                }
                if !allDirectLiveMask {
                    out += "                if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
                }
                let directArgPtr = allDirectNoArgs ? "NULL" : argExpr
                let directPad = allDirectLiveMask ? "CH_FRAME_LIVE_MASK_FLAG" : "0u"
                out += "                _nxt->regs = _newRegs; _nxt->argPtr = \(directArgPtr); _nxt->fnId = _calleeFnId; _nxt->closure = _clOff;\n"
                out += "                _nxt->thisVal = _thisVal; _nxt->newTarget = CH_ETAG_UNDEFINED; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = \(directPad); _nxt->savedIp = NULL;\n"
                out += "                vm->fp = _nxt; vm->aotDepth++;\n"
                if !arityFilteredDirect.isEmpty {
                    out += "                uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
                    for (ci, cid) in arityFilteredDirect.enumerated() {
                        let kw = ci == 0 ? "if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u, 1))" : "else if (_calleeFnId == _baseFn + \(cid)u)"
                        out += "                \(kw) { _st = \(prefix)_fn_\(cid)(vm, _nxt, &_ret); }\n"
                    }
                    if allDirectNoArgs || allDirectLiveMask {
                        out += "                else {\n"
                        if allDirectLiveMask {
                            out += "                    if (_cfm->numRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cfm->numRegs - \(argc)u);\n"
                            out += "                    _nxt->pad = 0u;\n"
                        }
                        if allDirectNoArgs {
                            emitExtraArgSpill("                    ")
                            out += "                    _nxt->argPtr = \(argExpr);\n"
                        }
                        out += "                    _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
                        out += "                }\n"
                    } else {
                        out += "                else { _st = _cfm->aotFn(vm, _nxt, &_ret); }\n"
                    }
                } else {
                    out += "                _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
                }
                out += "                vm->aotDepth--; vm->fp = fp;\n"
                out += "            }\n"
            }
            out += "        }\n"
            out += "        if (__builtin_expect(!_fastCall, 0)) {\n"
            if allDirectNoArgs { emitExtraArgSpill("            ") }
            out += "            _st = ch_aot_call_generic(vm, fp, \(nregs)u, _callee, _thisVal, \(argExpr), \(argc)u, &_ret);\n"
            out += "        }\n"
        }
        if methodAtom != nil {
            out += "    L_call_tail_\(callPc): ;\n"
        }
        out += reloadCode(mask: reloadEndMask, scalarRegs: scalarRegs, indent: "        ")
        out += checkStatusCode("_st", indent: "        ")
        out += "        r\(dst) = _ret;\n"
        if hasFastCallPath {
            out += "    L_call_done_\(callPc): ;\n"
        }
        if sraTracked.contains(dst) && (mayBeSra.contains(dst) || sraEmittedDoneJump) {
            out += "        _sraRef_\(dst) = 0u;\n"
        }
        if sraEmittedDoneJump {
            out += "    L_call_done_sra_\(callPc): ;\n"
            mayBeSra.insert(dst)
        } else {
            mayBeSra.remove(dst)
        }
        out += "    }\n"
        return !matchingUnboxed.isEmpty
            || matchingLeaves.contains(where: { !$0.mutatesExisting })
            || emitArrayJoinFast || emitArrayIndexOfFast || emitArrayIncludesFast
            || emitStrCharCodeAtFast || emitArrayIsArrayFast || emitRequireObjFast || emitToNumericFast
            || emitMath1Fast != nil || emitMath2Fast != nil
    }

    @discardableResult
    private static func emitConstruct(
        dst: Int,
        calleeReg: Int,
        argc: Int,
        nregs: Int,
        scalarRegs: RegSet,
        useCompactOps: Bool = false,
        hasPropCache: Bool = false,
        spillMask: RegSet,
        reloadEndMask: RegSet,
        liveOutMask: RegSet = RegSet(),
        curFnId: Int,
        ctorPc: Int,
        module: BytecodeModule,
        prefix: String,
        ctorLeavesById: [Int: InlineCtorLeafSpec],
        forwardingWrappers: [Int: ForwardingCtorWrapperSpec],
        directCandidates: [Int],
        globalHint: String? = nil,
        sraPlan: SraFunctionPlan? = nil,
        mayBeSra: inout Set<Int>,
        usedCtorLeafIds: inout Set<Int>,
        usedForwardingWrapperIds: inout Set<Int>,
        usedSraLayoutIds: inout Set<Int>,
        into out: inout String
    ) -> Bool {
        var matchingCtorLeaves: [InlineCtorLeafSpec] = []
        var matchingWrapper: ForwardingCtorWrapperSpec? = nil
        if directCandidates.count == 1,
           let cid = directCandidates.first {
            if let spec = ctorLeavesById[cid],
               argc <= spec.numParams,
               spec.insts.count <= 32 {
                matchingCtorLeaves.append(spec)
            } else if let wspec = forwardingWrappers[cid], argc <= 8 {
                matchingWrapper = wspec
                usedForwardingWrapperIds.insert(cid)
            }
        }
        let emitArrayCtorFast = matchingWrapper == nil && matchingCtorLeaves.isEmpty && argc <= 1 && globalHint == "Array"
        for spec in matchingCtorLeaves {
            usedCtorLeafIds.insert(spec.fnId)
        }
        let matchingCtorIds = Set(matchingCtorLeaves.map { $0.fnId })
        let devirtCtors: [Int] = {
            let exact = directCandidates.filter { $0 < module.functions.count && Int(module.functions[$0].numParams) == argc && !matchingCtorIds.contains($0) }
            let pool = exact.isEmpty ? (directCandidates.count <= 2 ? directCandidates.filter { !matchingCtorIds.contains($0) } : []) : exact
            return pool.count <= 2 ? pool : []
        }()
        let argExpr = argc > 0 ? "&fregs[\(calleeReg + 1)]" : "NULL"
        out += "    {\n"
        if let sp = sraPlan, let targetSlot = sp.producerSlotAtPc[ctorPc],
           let cLayouts = sp.constructLayoutsAtPc[ctorPc], !cLayouts.isEmpty {
            for tr in sp.trackedRegs where tr != dst && mayBeSra.contains(tr) && liveOutMask.contains(tr) {
                out += "        if (__builtin_expect(_sraRef_\(tr) == \(targetSlot + 1)u, 0)) { CH_SRA_MAT_SLOT(\(spillMask.w0)ULL, \(targetSlot)u, \(tr)u); }\n"
            }
        }
        out += "        uint64_t _ctor = r\(calleeReg);\n"
        var sraCtorEmittedJump = false
        if let sp = sraPlan, let targetSlot = sp.producerSlotAtPc[ctorPc],
           let cLayouts = sp.constructLayoutsAtPc[ctorPc], !cLayouts.isEmpty {
            // Check all arguments are numbers before attempting zero-allocation SRA construction.
            let numChecks = (0..<argc).map { "ch_is_number(r\(calleeReg + 1 + $0))" }.joined(separator: " && ")
            out += "        if (__builtin_expect(vm->gcStress == 0 && vm->hasFuelLimit == 0 && vm->debugFlags == 0 && ch_is_closure(_ctor)\(numChecks.isEmpty ? "" : " && \(numChecks)"), 1)) {\n"
            out += "            uint32_t _sClOff = ch_as_ptr(_ctor);\n"
            out += "            if (__builtin_expect(_sClOff != 0u, 1)) {\n"
            out += "                ChClosureCell _sCl; memcpy(&_sCl, cage + _sClOff, sizeof(_sCl));\n"
            out += "                if (__builtin_expect((_sCl.header.flags & CH_FLAG_NON_CTOR) == 0 && _sCl.env != 0u && (_sCl.header.extra & CH_UNMAT_FN_BIT) == 0 && _sCl.header.extra < vm->numFuncs, 1)) {\n"
            out += "                    uint32_t _sBase = _curFnId - \(curFnId)u;\n"
            out += "                    uint32_t _sEp = vm->picEpoch;\n"
            for lay in cLayouts {
                usedSraLayoutIds.insert(lay.layoutId)
                let initIcsStr = lay.fieldInitIcs.map { "\($0)u" }.joined(separator: ", ")
                if let wid = lay.wrapperFnId {
                    out += "                    if (_sCl.header.extra == _sBase + \(wid)u) {\n"
                    out += "                        const ChFuncMeta *_sWfm = &vm->funcs[_sBase + \(wid)u];\n"
                    out += "                        uint32_t _sInitCl = 0u, _sInitFn = 0u, _sSh = 0u;\n"
                    out += "                        static const uint16_t _sIcs[\(lay.numFields)] = { \(initIcsStr) };\n"
                    out += "                        if (__builtin_expect(_sWfm->pad1 == (uint16_t)vm->padFast && (_sWfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) == 0 && ch_aot_lookup_ctor_init_wrapper(vm, cage, _sEp, _sCl.env, _sBase + \(wid)u, _sWfm, \(lay.wrapperInitIc)u, \(lay.wrapperApplyIc)u, &_sInitCl, &_sInitFn) && _sInitFn == _sBase + \(lay.initFnId)u && ch_aot_sra_verify_init_ics(_sEp, _sCl.env, vm->funcs[_sInitFn].ics, _sIcs, \(lay.numFields)u, &_sSh), 1)) {\n"
                } else {
                    out += "                    if (_sCl.header.extra == _sBase + \(lay.initFnId)u) {\n"
                    out += "                        const ChFuncMeta *_sIfm = &vm->funcs[_sBase + \(lay.initFnId)u];\n"
                    out += "                        uint32_t _sSh = 0u;\n"
                    out += "                        static const uint16_t _sIcs[\(lay.numFields)] = { \(initIcsStr) };\n"
                    out += "                        if (__builtin_expect(_sIfm->pad1 == (uint16_t)vm->padFast && (_sIfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) == 0 && ch_aot_sra_verify_init_ics(_sEp, _sCl.env, _sIfm->ics, _sIcs, \(lay.numFields)u, &_sSh), 1)) {\n"
                }
                out += "                            _sraSlots[\(targetSlot)].ctor = _ctor;\n"
                out += "                            _sraSlots[\(targetSlot)].shape = _sSh;\n"
                out += "                            _sraSlots[\(targetSlot)].epoch = _sEp;\n"
                out += "                            _sraSlots[\(targetSlot)].layout = \(lay.layoutId)u;\n"
                for fi in 0..<lay.numFields {
                    out += "                            { double _sf = ch_u64_to_f64(r\(calleeReg + 1 + fi)); "
                    if lay.falsyZeroDefaults[fi] {
                        out += "if (_sf == 0.0 || isnan(_sf)) _sf = 0.0; "
                    }
                    out += "_sraSlots[\(targetSlot)].f[\(fi)] = _sf; }\n"
                }
                for tr in sp.trackedRegs where tr != dst && mayBeSra.contains(tr) && !liveOutMask.contains(tr) {
                    out += "                            if (_sraRef_\(tr) == \(targetSlot + 1)u) _sraRef_\(tr) = 0u;\n"
                }
                out += "                            r\(dst) = _ctor;\n"
                out += "                            _sraRef_\(dst) = \(targetSlot + 1)u;\n"
                out += "                            goto L_ctor_done_sra_\(ctorPc);\n"
                out += "                        }\n"
                out += "                    }\n"
            }
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
            sraCtorEmittedJump = true
        }
        if emitArrayCtorFast {
            out += "        if (__builtin_expect(vm->hasFuelLimit == 0, 1)) {\n"
            out += "            uint64_t _arrRet = CH_ETAG_UNDEFINED;\n"
            if argc == 0 {
                out += "            if (__builtin_expect(ch_try_new_array_ctor_0_fast(vm, _ctor, &_arrRet), 1)) { r\(dst) = _arrRet; goto L_ctor_done_\(ctorPc); }\n"
            } else {
                out += "            if (__builtin_expect(ch_try_new_array_ctor_1_fast(vm, _ctor, r\(calleeReg + 1), &_arrRet), 1)) { r\(dst) = _arrRet; goto L_ctor_done_\(ctorPc); }\n"
            }
            out += "        }\n"
        }
        if let wspec = matchingWrapper {
            out += "        {\n"
            if argc <= 3 {
                let wa0 = argc > 0 ? "r\(calleeReg + 1)" : "CH_ETAG_UNDEFINED"
                let wa1 = argc > 1 ? "r\(calleeReg + 2)" : "CH_ETAG_UNDEFINED"
                let wa2 = argc > 2 ? "r\(calleeReg + 3)" : "CH_ETAG_UNDEFINED"
                out += "            uint64_t _wRet = \(prefix)_inlwrap3_\(wspec.fnId)(vm, ((uint64_t)(_curFnId - \(curFnId)u) << 32) | \(argc)u, _ctor, \(wa0), \(wa1), \(wa2));\n"
            } else {
                let argList = (0..<argc).map { "r\(calleeReg + 1 + $0)" }.joined(separator: ", ")
                out += "            uint64_t _wa[\(argc)] = { \(argList) };\n"
                out += "            uint64_t _wRet = \(prefix)_inlwrapN_\(wspec.fnId)(vm, _curFnId - \(curFnId)u, _ctor, _wa, \(argc)u);\n"
            }
            out += "            if (__builtin_expect(_wRet != CH_ETAG_EMPTY, 1)) { r\(dst) = _wRet; goto L_ctor_done_\(ctorPc); }\n"
            out += "        }\n"
        }
        if !matchingCtorLeaves.isEmpty {
            out += "        if (__builtin_expect(ch_is_closure(_ctor) && vm->hasFuelLimit == 0 && vm->gcStress == 0 && vm->debugFlags == 0, 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_ctor);\n"
            out += "            if (__builtin_expect(_clOff != 0, 1)) {\n"
            out += "                ChClosureCell _cl; memcpy(&_cl, cage + _clOff, sizeof(_cl));\n"
            out += "                if (__builtin_expect((_cl.header.flags & CH_FLAG_NON_CTOR) == 0 && _cl.env != 0 && (_cl.header.extra & CH_UNMAT_FN_BIT) == 0 && _cl.header.extra < vm->numFuncs, 1)) {\n"
            out += "                    uint32_t _calleeFnId = _cl.header.extra;\n"
            out += "                    const ChFuncMeta *_cfm = &vm->funcs[_calleeFnId];\n"
            out += "                    if (__builtin_expect(_cfm->pad1 == (uint16_t)vm->padFast && (_cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) == 0, 1)) {\n"
            out += "                        uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
            out += "                        uint32_t _localId = _calleeFnId - _baseFn;\n"
            out += "                        uint64_t _inlRet = CH_ETAG_UNDEFINED;\n"
            for spec in matchingCtorLeaves {
                var argStr = "vm, cage, _cfm, _clOff, _cl.env"
                for i in 0..<spec.numParams {
                    argStr += i < argc ? ", r\(calleeReg + 1 + i)" : ", CH_ETAG_UNDEFINED"
                }
                argStr += ", &_inlRet"
                out += "                        if (_localId == \(spec.fnId)u) {\n"
                out += "                            if (__builtin_expect(\(prefix)_inlctor_\(spec.fnId)(\(argStr)), 1)) { r\(dst) = _inlRet; goto L_ctor_done_\(ctorPc); }\n"
                out += "                        }\n"
            }
            out += "                    }\n"
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
        }
        out += spillCode(mask: spillMask, scalarRegs: scalarRegs, clearPropCache: hasPropCache, mayBeSra: mayBeSra, indent: "        ")
        if !mayBeSra.isEmpty {
            out += "        _ctor = r\(calleeReg);\n"
        }
        out += "        uint64_t _out = CH_ETAG_UNDEFINED;\n"
        if useCompactOps || matchingWrapper != nil || !matchingCtorLeaves.isEmpty || emitArrayCtorFast {
            out += "        int32_t _st = ch_aot_construct_generic(vm, fp, \(nregs)u, fregs[\(calleeReg)], \(argExpr), \(argc)u, &_out);\n"
        } else {
            out += "        int32_t _st = CH_DISPATCH_OK;\n"
            out += "        int _fast = 0;\n"
            out += "        if (__builtin_expect(ch_is_closure(_ctor) && vm->hasFuelLimit == 0 && vm->gcStress == 0 && vm->aotDepth < CH_AOT_MAX_DEPTH, 1)) {\n"
            out += "            uint32_t _clOff = ch_as_ptr(_ctor);\n"
            out += "            if (__builtin_expect(_clOff != 0, 1)) {\n"
            out += "                ChClosureCell _cl; memcpy(&_cl, cage + _clOff, sizeof(_cl));\n"
            out += "                uint32_t _calleeFnId = _cl.header.extra;\n"
            out += "                const ChFuncMeta *_cfm;\n"
            out += "                if (__builtin_expect((_cl.header.flags & CH_FLAG_NON_CTOR) == 0 && _cl.env != 0 && _calleeFnId < vm->numFuncs && (_cfm = &vm->funcs[_calleeFnId])->pad1 == (uint16_t)vm->padFast && (_cfm->pad0 & CH_FUNC_FLAG_DERIVED_CTOR) == 0 && _cfm->aotFn != NULL, 1)) {\n"
            out += "                    uint32_t _cRegs = _cfm->numRegs;\n"
            out += "                    uint32_t _extra = \(argc)u > _cRegs ? \(argc)u : 0u;\n"
            out += "                    ChCallFrame *_nxt = fp + 1;\n"
            out += "                    uint64_t *_base = fregs + \(nregs);\n"
            out += "                    uint64_t *_newRegs = _base + _extra;\n"
            out += "                    uint32_t _cap = _cfm->ctorInlineCap;\n"
            out += "                    uint32_t _objSize = (uint32_t)((sizeof(ChObjectCell) + (size_t)_cap * 4u + 7u) & ~7u);\n"
            out += "                    uint32_t _objOff = vm->nurseryPtr;\n"
            out += "                    if (__builtin_expect(_cap != 0u && _nxt < vm->frameEnd && _newRegs + _cRegs <= vm->regEnd && _objOff + _objSize <= vm->nurseryEnd && _objOff + _objSize >= _objOff, 1)) {\n"
            out += "                        _fast = 1;\n"
            out += "                        vm->nurseryPtr = _objOff + _objSize;\n"
            out += "                        ChObjectCell _oc = { { CH_CELL_OBJECT, vm->allocFlags, (uint16_t)_cap, 0 }, 0, _cl.env };\n"
            out += "                        memcpy(cage + _objOff, &_oc, sizeof(_oc));\n"
            out += "                        ch_fill_undefined_slots(cage + _objOff + sizeof(ChObjectCell), _cap);\n"
            if argc > 0 {
                out += "                        if (__builtin_expect(_extra != 0, 0)) {\n"
                for i in 0..<argc {
                    out += "                            _base[\(i)] = r\(calleeReg + 1 + i);\n"
                }
                out += "                        }\n"
                for i in 0..<argc {
                    out += "                        if (\(i)u < _cRegs) _newRegs[\(i)] = r\(calleeReg + 1 + i);\n"
                }
            }
            out += "                        if (_cRegs > \(argc)u) ch_fill_undefined_regs(_newRegs + \(argc)u, _cRegs - \(argc)u);\n"
            out += "                        _nxt->regs = _newRegs; _nxt->argPtr = _extra != 0 ? _base : \(argc > 0 ? "&fregs[\(calleeReg + 1)]" : "_newRegs");\n"
            out += "                        _nxt->fnId = _calleeFnId; _nxt->closure = _clOff; _nxt->thisVal = CH_PTAG_OBJECT | (uint64_t)_objOff;\n"
            out += "                        _nxt->newTarget = _ctor; _nxt->argc = \(argc)u; _nxt->tryDepth = 0; _nxt->pad = 0u; _nxt->savedIp = NULL;\n"
            out += "                        vm->fp = _nxt; vm->aotDepth++;\n"
            out += "                        uint64_t _ret = CH_ETAG_UNDEFINED;\n"
            if !devirtCtors.isEmpty {
                out += "                        uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
                for (ci, cid) in devirtCtors.enumerated() {
                    let kw = ci == 0 ? "if (__builtin_expect(_calleeFnId == _baseFn + \(cid)u, 1))" : "else if (_calleeFnId == _baseFn + \(cid)u)"
                    out += "                        \(kw) { _st = \(prefix)_fn_\(cid)(vm, _nxt, &_ret); }\n"
                }
                out += "                        else { _st = _cfm->aotFn(vm, _nxt, &_ret); }\n"
            } else {
                out += "                        _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
            }
            out += "                        vm->aotDepth--;\n"
            out += "                        uint64_t _instVal = _nxt->thisVal;\n"
            out += "                        vm->fp = fp;\n"
            out += "                        if (__builtin_expect(_st == CH_DISPATCH_OK, 1)) {\n"
            out += "                            _out = (ch_is_object(_ret) || ch_is_closure(_ret)) ? _ret : _instVal;\n"
            out += "                        }\n"
            out += "                    }\n"
            out += "                }\n"
            out += "            }\n"
            out += "        }\n"
            out += "        if (__builtin_expect(!_fast, 0)) {\n"
            out += "            _st = ch_aot_construct_generic(vm, fp, \(nregs)u, fregs[\(calleeReg)], \(argExpr), \(argc)u, &_out);\n"
            out += "        }\n"
        }
        out += reloadCode(mask: reloadEndMask, scalarRegs: scalarRegs, indent: "        ")
        out += checkStatusCode("_st", indent: "        ")
        out += "        r\(dst) = _out;\n"
        if !matchingCtorLeaves.isEmpty || matchingWrapper != nil || emitArrayCtorFast {
            out += "    L_ctor_done_\(ctorPc): ;\n"
        }
        if sraPlan?.trackedRegSet.contains(dst) == true && (mayBeSra.contains(dst) || sraCtorEmittedJump) {
            out += "        _sraRef_\(dst) = 0u;\n"
        }
        if sraCtorEmittedJump {
            out += "    L_ctor_done_sra_\(ctorPc): ;\n"
            mayBeSra.insert(dst)
        } else {
            mayBeSra.remove(dst)
        }
        out += "    }\n"
        return !matchingCtorLeaves.isEmpty || matchingWrapper != nil || emitArrayCtorFast
    }

    private static func emitFusedApplyArguments(
        origArgsReg: Int,
        argsReg: Int,
        dst: Int,
        fnReg: Int,
        thisArgReg: Int,
        applyAtom: UInt32,
        applyIc: UInt32,
        callPc: Int,
        nregs: Int,
        scalarRegs: RegSet,
        spillBefore: RegSet,
        spillCall: RegSet,
        reloadAfter: RegSet,
        curFnId: Int,
        prefix: String,
        regEntryMask: [Bool] = [],
        reg6EntryMask: [Bool] = [],
        initLeafCandidates: [InlineCtorLeafSpec] = [],
        into out: inout String
    ) {
        out += "    /* Zero-allocation fn.apply(thisArg, arguments) forwarding @pc \(callPc) */\n"
        out += "    {\n"
        out += "        uint64_t _targetFn = r\(fnReg);\n"
        out += "        uint64_t _applyFn = CH_ETAG_UNDEFINED;\n"
        out += "        uint32_t _accFn = 0;\n"
        out += "        int _hit = (r\(origArgsReg) == CH_ETAG_EMPTY) ? ch_aot_get_closure_proto_method(vm, cage, vm->picEpoch, _targetFn, &ics[\(applyIc)], &_applyFn, &_accFn) : 0;\n"
        out += "        int _fwdDone = 0;\n"
        out += "        if (__builtin_expect(_hit == 1 && vm->hasFuelLimit == 0 && vm->aotDepth < CH_AOT_MAX_DEPTH && ch_is_object(_applyFn) && ch_is_closure(_targetFn), 1)) {\n"
        out += "            uint32_t _aOff = ch_as_ptr(_applyFn);\n"
        out += "            uint32_t _clOff = ch_as_ptr(_targetFn);\n"
        out += "            if (__builtin_expect(_aOff != 0 && _clOff != 0, 1)) {\n"
        out += "                ChCellHeader _aHdr; memcpy(&_aHdr, cage + _aOff, sizeof(_aHdr));\n"
        out += "                ChCellHeader _clHdr; memcpy(&_clHdr, cage + _clOff, sizeof(_clHdr));\n"
        out += "                if (__builtin_expect(_aHdr.kind == CH_CELL_NATIVE_FN && _aHdr.aux == CH_NATIVE_FAST_FN_APPLY && (_aHdr.flags & CH_FLAG_JSI_HOST_FN) == 0 && (_clHdr.flags & CH_FLAG_CLASS_CTOR) == 0 && (_clHdr.extra & CH_UNMAT_FN_BIT) == 0 && _clHdr.extra < vm->numFuncs, 1)) {\n"
        out += "                    uint32_t _calleeFnId = _clHdr.extra;\n"
        out += "                    const ChFuncMeta *_cfm = &vm->funcs[_calleeFnId];\n"
        out += "                    if (__builtin_expect(_cfm->pad1 == (uint16_t)vm->padFast, 1)) {\n"
        out += "                        uint32_t _fwdArgc = fp->argc;\n"
        if !initLeafCandidates.isEmpty {
            out += "                        if (__builtin_expect(fp->newTarget != CH_ETAG_UNDEFINED && r\(thisArgReg) == fp->thisVal && ch_is_object(r\(thisArgReg)) && vm->debugFlags == 0 && vm->gcStress == 0, 1)) {\n"
            out += "                            uint32_t _thisOff = ch_as_ptr(r\(thisArgReg));\n"
            out += "                            ChObjectCell _toc; memcpy(&_toc, cage + _thisOff, sizeof(_toc));\n"
            out += "                            if (__builtin_expect(_toc.header.kind == CH_CELL_OBJECT && _toc.header.extra == 0u && _toc.header.flags == vm->allocFlags && _toc.header.aux <= 16u, 1)) {\n"
            out += "                                uint32_t _baseFn = _curFnId - \(curFnId)u;\n"
            out += "                                uint32_t _localId = _calleeFnId - _baseFn;\n"
            out += "                                uint64_t _inlRet = CH_ETAG_UNDEFINED;\n"
            out += "                                uint32_t _savedNursery = vm->nurseryPtr;\n"
            out += "                                uint32_t _ep = vm->picEpoch;\n"
            out += "                                const uint64_t *_srcArgs = fp->argPtr;\n"
            out += "                                (void)_srcArgs;\n"
            out += "                                int _triedInl = 0;\n"
            out += "                                switch (_localId) {\n"
            for spec in initLeafCandidates {
                var argStr = "vm, cage, _ep, _cfm, _clOff, _thisOff, _toc.proto, _toc.header.aux"
                for p in 0..<spec.numParams {
                    argStr += ", (\(p)u < _fwdArgc ? _srcArgs[\(p)] : CH_ETAG_UNDEFINED)"
                }
                argStr += ", &_inlRet"
                out += "                                case \(spec.fnId)u:\n"
                out += "                                    _triedInl = 1;\n"
                out += "                                    if (__builtin_expect(\(prefix)_inlinit_\(spec.fnId)(\(argStr)), 1)) { _fwdDone = 1; r\(dst) = _inlRet; }\n"
                out += "                                    break;\n"
            }
            out += "                                default: break;\n"
            out += "                                }\n"
            out += "                                if (__builtin_expect(_triedInl && !_fwdDone, 0)) {\n"
            out += "                                    vm->nurseryPtr = _savedNursery;\n"
            out += "                                    uint32_t _zSh = 0u;\n"
            out += "                                    memcpy(cage + _thisOff + offsetof(ChCellHeader, extra), &_zSh, 4);\n"
            out += "                                    ch_fill_undefined_slots(cage + _thisOff + sizeof(ChObjectCell), _toc.header.aux);\n"
            out += "                                }\n"
            out += "                            }\n"
            out += "                        }\n"
            out += "                        if (!_fwdDone) {\n"
        }
        out += "                        uint32_t _cRegs = _cfm->numRegs;\n"
        out += "                        uint32_t _extra = _fwdArgc > _cRegs ? _fwdArgc : 0u;\n"
        out += "                        ChCallFrame *_nxt = fp + 1;\n"
        out += "                        uint64_t *_base = fregs + \(nregs);\n"
        out += "                        uint64_t *_newRegs = _base + _extra;\n"
        out += "                        if (__builtin_expect(_nxt < vm->frameEnd && _newRegs + _cRegs <= vm->regEnd, 1)) {\n"
        out += "                            _fwdDone = 1;\n"
        out += spillCode(mask: spillBefore, scalarRegs: scalarRegs, indent: "                            ")
        out += "                            const uint64_t *_srcArgs = fp->argPtr;\n"
        out += "                            if (__builtin_expect(_extra != 0, 0)) {\n"
        out += "                                for (uint32_t _i = 0; _i < _extra; _i++) _base[_i] = _srcArgs[_i];\n"
        out += "                            }\n"
        out += "                            uint32_t _copy = _fwdArgc < _cRegs ? _fwdArgc : _cRegs;\n"
        out += "                            for (uint32_t _i = 0; _i < _copy; _i++) _newRegs[_i] = _srcArgs[_i];\n"
        out += "                            if (_cRegs > _copy) ch_fill_undefined_regs(_newRegs + _copy, _cRegs - _copy);\n"
        out += "                            _nxt->regs = _newRegs;\n"
        out += "                            _nxt->argPtr = _extra != 0 ? _base : (_fwdArgc > 0 ? _srcArgs : NULL);\n"
        out += "                            _nxt->fnId = _calleeFnId;\n"
        out += "                            _nxt->closure = _clOff;\n"
        out += "                            _nxt->thisVal = r\(thisArgReg);\n"
        out += "                            _nxt->newTarget = CH_ETAG_UNDEFINED;\n"
        out += "                            _nxt->argc = (uint16_t)_fwdArgc;\n"
        out += "                            _nxt->tryDepth = 0;\n"
        out += "                            _nxt->pad = 0u;\n"
        out += "                            _nxt->savedIp = NULL;\n"
        out += "                            vm->fp = _nxt;\n"
        out += "                            uint64_t _ret = CH_ETAG_UNDEFINED;\n"
        out += "                            int32_t _st;\n"
        out += "                            if (_cfm->aotFn != NULL) {\n"
        out += "                                vm->aotDepth++;\n"
        out += "                                _st = _cfm->aotFn(vm, _nxt, &_ret);\n"
        out += "                                vm->aotDepth--;\n"
        out += "                            } else {\n"
        out += "                                _st = ch_slow_dispatch_interpreted(vm, _nxt, &_ret);\n"
        out += "                            }\n"
        out += "                            vm->fp = fp;\n"
        out += reloadCode(mask: reloadAfter, scalarRegs: scalarRegs, indent: "                            ")
        out += checkStatusCode("_st", indent: "                            ")
        out += "                            r\(dst) = _ret;\n"
        out += "                        }\n"
        if !initLeafCandidates.isEmpty {
            out += "                        }\n"
        }
        out += "                    }\n"
        out += "                }\n"
        out += "            }\n"
        out += "        }\n"
        out += "        if (__builtin_expect(!_fwdDone, 0)) {\n"
        out += "            if (r\(origArgsReg) != CH_ETAG_EMPTY) {\n"
        if argsReg != origArgsReg {
            out += "                r\(argsReg) = r\(origArgsReg);\n"
        }
        out += "            } else {\n"
        out += spillCode(mask: spillBefore, scalarRegs: scalarRegs, indent: "                ")
        out += "                uint64_t _argsOut = CH_ETAG_UNDEFINED;\n"
        out += "                int32_t _stA = ch_slow_new_arguments(vm, fp, 0xffffu, &_argsOut);\n"
        out += reloadCode(mask: spillBefore, scalarRegs: scalarRegs, indent: "                ")
        out += checkStatusCode("_stA", indent: "                ")
        out += "                r\(argsReg) = _argsOut;\n"
        out += "            }\n"
        var emptyUsed: Set<Int> = []
        var emptyMayBeSra: Set<Int> = []
        var emptySraLeaves: Set<Int> = []
        var emptySraLayouts: Set<Int> = []
        emitCall(
            dst: dst,
            calleeReg: fnReg,
            argc: 2,
            methodAtom: applyAtom,
            icIdx: applyIc,
            hasExplicitThis: false,
            nregs: nregs,
            scalarRegs: scalarRegs,
            spillMask: spillCall,
            reloadMidMask: spillCall,
            reloadEndMask: reloadAfter,
            curFnId: curFnId,
            callPc: callPc,
            prefix: prefix,
            regEntryMask: regEntryMask,
            inlineLeaves: [],
            inlineLeavesById: [:],
            directCandidates: [],
            mayBeSra: &emptyMayBeSra,
            usedInlineLeafIds: &emptyUsed,
            usedSraLeafIds: &emptySraLeaves,
            usedSraLayoutIds: &emptySraLayouts,
            into: &out
        )
        out += "        }\n"
        out += "    }\n"
    }

    // MARK: - Integer Switch Jump Table Detection

    struct IntSwitchChain {
        let startPc: Int
        let endPc: Int
        let discReg: Int
        let tmpReg: Int
        let condReg: Int
        let cases: [(val: Int, targetPc: Int)]
    }

    private static func detectIntSwitchChains(insts: [DecodedInst], labelPcs: Set<Int>) -> [Int: IntSwitchChain] {
        var result: [Int: IntSwitchChain] = [:]
        var i = 0
        while i + 2 < insts.count {
            func parseTriplet(_ idx: Int) -> (disc: Int, tmp: Int, cond: Int, val: Int, target: Int, endPc: Int)? {
                guard idx + 2 < insts.count else { return nil }
                let i0 = insts[idx], i1 = insts[idx + 1], i2 = insts[idx + 2]
                guard i0.op == UInt32(CH_OP_LOAD_INT.rawValue),
                      i1.op == UInt32(CH_OP_STRICT_EQ.rawValue),
                      i2.op == UInt32(CH_OP_JMP_TRUE.rawValue),
                      i2.a == i1.a,
                      i2.sbx >= 0,
                      !labelPcs.contains(i1.pc),
                      !labelPcs.contains(i2.pc) else {
                    return nil
                }
                let tmp = i0.a
                let disc: Int
                if i1.b == tmp && i1.c != tmp {
                    disc = i1.c
                } else if i1.c == tmp && i1.b != tmp {
                    disc = i1.b
                } else {
                    return nil
                }
                guard i1.a != disc && i1.a != tmp else { return nil }
                let target = i2.pc + 1 + i2.sbx
                return (disc, tmp, i1.a, i0.sbx, target, i2.pc + i2.len)
            }

            guard let first = parseTriplet(i) else {
                i += 1
                continue
            }
            var cases: [(val: Int, targetPc: Int)] = [(first.val, first.target)]
            var seen: Set<Int> = [first.val]
            var endPc = first.endPc
            var j = i + 3
            while j + 2 < insts.count {
                if labelPcs.contains(insts[j].pc) { break }
                guard let next = parseTriplet(j),
                      next.disc == first.disc,
                      next.tmp == first.tmp,
                      next.cond == first.cond,
                      !seen.contains(next.val) else {
                    break
                }
                seen.insert(next.val)
                cases.append((next.val, next.target))
                endPc = next.endPc
                j += 3
            }
            if cases.count >= 3 {
                result[insts[i].pc] = IntSwitchChain(
                    startPc: insts[i].pc,
                    endPc: endPc,
                    discReg: first.disc,
                    tmpReg: first.tmp,
                    condReg: first.cond,
                    cases: cases
                )
                i = j
            } else {
                i += 1
            }
        }
        return result
    }

    private static func emitIntSwitchChain(_ sw: IntSwitchChain, into out: inout String) {
        out += "    /* Integer switch jump table (\(sw.cases.count) cases) @pc \(sw.startPc) -> \(sw.endPc) */\n"
        out += "    if (__builtin_expect(ch_is_number(r\(sw.discReg)), 1)) {\n"
        out += "        double _swd = ch_u64_to_f64(r\(sw.discReg));\n"
        out += "        int64_t _swi = (_swd >= -2147483648.0 && _swd <= 2147483647.0) ? (int64_t)_swd : INT64_MIN;\n"
        out += "        if (__builtin_expect((double)_swi == _swd, 1)) {\n"
        out += "            switch (_swi) {\n"
        for c in sw.cases {
            out += "                case \(c.val): r\(sw.tmpReg) = ch_f64_to_u64_nonan((double)\(c.val)); r\(sw.condReg) = CH_ETAG_TRUE; goto L_pc_\(c.targetPc);\n"
        }
        out += "                default: break;\n"
        out += "            }\n"
        out += "        }\n"
        out += "    }\n"
        let lastVal = sw.cases.last!.val
        out += "    r\(sw.tmpReg) = ch_f64_to_u64_nonan((double)\(lastVal));\n"
        out += "    r\(sw.condReg) = CH_ETAG_FALSE;\n"
    }

    // MARK: - Hashed String Switch Detection

    struct StringSwitchCase {
        let bytes: [UInt8]
        let hash: UInt32
        let targetPc: Int
    }

    struct StringSwitchChain {
        let startPc: Int
        let endPc: Int
        let discReg: Int
        let tmpReg: Int
        let condReg: Int
        let cases: [StringSwitchCase]
    }

    private static func fnv1a32Bytes(_ bytes: [UInt8]) -> UInt32 {
        var h: UInt32 = 2166136261
        for b in bytes {
            h ^= UInt32(b)
            h &*= 16777619
        }
        return h
    }

    private static func containsLoneSurrogateSentinel(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 3 else { return false }
        var i = 0
        while i + 2 < bytes.count {
            if bytes[i] == 0xEE && bytes[i + 1] == 0x80 && bytes[i + 2] == 0x84 {
                return true
            }
            i += 1
        }
        return false
    }

    private static func cEscapedByteLiteral(_ bytes: [UInt8]) -> String {
        var s = "\""
        s.reserveCapacity(bytes.count + 2)
        for b in bytes {
            // Printable ASCII excluding `"`, `\`, and `?` (avoids C trigraphs).
            // All other bytes use 3-digit octal (never greedy in C, unlike \x).
            if b >= 0x20 && b <= 0x7E && b != 0x22 && b != 0x5C && b != 0x3F {
                s.append(Character(UnicodeScalar(b)))
            } else {
                let d2 = (b >> 6) & 7
                let d1 = (b >> 3) & 7
                let d0 = b & 7
                s.append("\\")
                s.append(Character(UnicodeScalar(48 + d2)))
                s.append(Character(UnicodeScalar(48 + d1)))
                s.append(Character(UnicodeScalar(48 + d0)))
            }
        }
        s.append("\"")
        return s
    }

    private static func detectStringSwitchChains(
        insts: [DecodedInst],
        strings: [String],
        labelPcs: Set<Int>,
        catchPcs: Set<Int>
    ) -> [Int: StringSwitchChain] {
        var result: [Int: StringSwitchChain] = [:]
        var i = 0
        while i + 2 < insts.count {
            func parseTriplet(_ idx: Int) -> (disc: Int, tmp: Int, cond: Int, bytes: [UInt8], target: Int, endPc: Int)? {
                guard idx + 2 < insts.count else { return nil }
                let i0 = insts[idx], i1 = insts[idx + 1], i2 = insts[idx + 2]
                guard i0.op == UInt32(CH_OP_LOAD_STR.rawValue),
                      i1.op == UInt32(CH_OP_STRICT_EQ.rawValue),
                      i2.op == UInt32(CH_OP_JMP_TRUE.rawValue),
                      i0.bx < strings.count,
                      i2.a == i1.a,
                      i2.sbx >= 0,
                      !labelPcs.contains(i1.pc),
                      !labelPcs.contains(i2.pc),
                      !catchPcs.contains(i1.pc),
                      !catchPcs.contains(i2.pc) else {
                    return nil
                }
                let tmp = i0.a
                let disc: Int
                if i1.b == tmp && i1.c != tmp {
                    disc = i1.c
                } else if i1.c == tmp && i1.b != tmp {
                    disc = i1.b
                } else {
                    return nil
                }
                guard i1.a != disc && i1.a != tmp else { return nil }
                let bytes = Array(strings[i0.bx].utf8)
                guard !containsLoneSurrogateSentinel(bytes) else { return nil }
                let target = i2.pc + 1 + i2.sbx
                return (disc, tmp, i1.a, bytes, target, i2.pc + i2.len)
            }

            guard !catchPcs.contains(insts[i].pc),
                  let first = parseTriplet(i) else {
                i += 1
                continue
            }
            var cases: [StringSwitchCase] = [
                StringSwitchCase(bytes: first.bytes, hash: fnv1a32Bytes(first.bytes), targetPc: first.target)
            ]
            var seen: Set<[UInt8]> = [first.bytes]
            var endPc = first.endPc
            var j = i + 3
            while j + 2 < insts.count {
                if labelPcs.contains(insts[j].pc) || catchPcs.contains(insts[j].pc) { break }
                guard let next = parseTriplet(j),
                      next.disc == first.disc,
                      next.tmp == first.tmp,
                      next.cond == first.cond else {
                    break
                }
                if seen.insert(next.bytes).inserted {
                    cases.append(StringSwitchCase(bytes: next.bytes, hash: fnv1a32Bytes(next.bytes), targetPc: next.target))
                }
                endPc = next.endPc
                j += 3
            }
            let startPc = insts[i].pc
            let allTargetsOutside = cases.allSatisfy { $0.targetPc >= endPc || $0.targetPc <= startPc }
            if cases.count >= 4 && allTargetsOutside {
                result[startPc] = StringSwitchChain(
                    startPc: startPc,
                    endPc: endPc,
                    discReg: first.disc,
                    tmpReg: first.tmp,
                    condReg: first.cond,
                    cases: cases
                )
                i = j
            } else {
                i += 1
            }
        }
        return result
    }

    private static func emitStringSwitchChain(_ sw: StringSwitchChain, into out: inout String) {
        out += "    /* Hashed string switch (\(sw.cases.count) cases) @pc \(sw.startPc) -> \(sw.endPc) */\n"
        out += "    {\n"
        out += "        uint32_t _swh = 0, _swlen = 0;\n"
        out += "        const uint8_t *_swp = NULL;\n"
        out += "        if (__builtin_expect(ch_str_hash_cached_bytes(cage, r\(sw.discReg), &_swh, &_swp, &_swlen), 1)) {\n"
        out += "            switch (_swh) {\n"
        var hashOrder: [UInt32] = []
        var buckets: [UInt32: [StringSwitchCase]] = [:]
        for c in sw.cases {
            if buckets[c.hash] == nil { hashOrder.append(c.hash) }
            buckets[c.hash, default: []].append(c)
        }
        for h in hashOrder {
            let hexH = String(h, radix: 16)
            out += "                case 0x\(hexH)u:\n"
            for c in buckets[h]! {
                if c.bytes.isEmpty {
                    out += "                    if (_swlen == 0u) { goto L_pc_\(c.targetPc); }\n"
                } else {
                    let lit = cEscapedByteLiteral(c.bytes)
                    out += "                    if (_swlen == \(c.bytes.count)u && memcmp(_swp, \(lit), \(c.bytes.count)u) == 0) { goto L_pc_\(c.targetPc); }\n"
                }
            }
            out += "                    break;\n"
        }
        out += "                default: break;\n"
        out += "            }\n"
        out += "        }\n"
        out += "    }\n"
    }

    // MARK: - `if / else if` Integer & String Cascade Switch Lowering

    struct IntIfElseChain {
        let startPc: Int
        let elsePc: Int
        let discReg: Int
        let allStrictEq: Bool
        let cases: [(val: Int, bodyPc: Int)]
    }

    private static func detectIntIfElseChains(
        insts: [DecodedInst],
        pcToInstIdx: [Int: Int],
        liveness: LivenessInfo,
        blockedPcs: Set<Int>,
        labelPcs: inout Set<Int>
    ) -> [Int: IntIfElseChain] {
        var result: [Int: IntIfElseChain] = [:]
        var coveredStarts = Set<Int>()
        for i in 0..<insts.count {
            let startPc = insts[i].pc
            if blockedPcs.contains(startPc) || coveredStarts.contains(startPc) { continue }

            func parseBranch(_ idx: Int) -> (disc: Int, tmp: Int, cond: Int, val: Int, isStrict: Bool, bodyPc: Int, nextPc: Int)? {
                guard idx + 2 < insts.count else { return nil }
                let i0 = insts[idx], i1 = insts[idx + 1], i2 = insts[idx + 2]
                guard i0.op == UInt32(CH_OP_LOAD_INT.rawValue),
                      (i1.op == UInt32(CH_OP_STRICT_EQ.rawValue) || i1.op == UInt32(CH_OP_EQ.rawValue)),
                      i2.op == UInt32(CH_OP_JMP_FALSE.rawValue),
                      i2.a == i1.a,
                      i2.sbx > 0,
                      !labelPcs.contains(i1.pc),
                      !labelPcs.contains(i2.pc) else {
                    return nil
                }
                let tmp = i0.a
                let disc: Int
                if i1.b == tmp && i1.c != tmp {
                    disc = i1.c
                } else if i1.c == tmp && i1.b != tmp {
                    disc = i1.b
                } else {
                    return nil
                }
                guard i1.a != disc && i1.a != tmp else { return nil }
                let bodyPc = i2.pc + i2.len
                let nextPc = i2.pc + 1 + i2.sbx
                guard nextPc > bodyPc else { return nil }
                return (disc, tmp, i1.a, i0.sbx, i1.op == UInt32(CH_OP_STRICT_EQ.rawValue), bodyPc, nextPc)
            }

            guard let first = parseBranch(i) else { continue }
            var cases: [(val: Int, bodyPc: Int)] = [(first.val, first.bodyPc)]
            var usedTmpCond: [(tmp: Int, cond: Int)] = [(first.tmp, first.cond)]
            var seenVals = Set<Int>([first.val])
            var visitedTests = Set<Int>([startPc])
            var allStrict = first.isStrict
            var curNextPc = first.nextPc
            while let nextIdx = pcToInstIdx[curNextPc],
                  !blockedPcs.contains(curNextPc),
                  !visitedTests.contains(curNextPc),
                  let br = parseBranch(nextIdx),
                  br.disc == first.disc,
                  !seenVals.contains(br.val) {
                visitedTests.insert(curNextPc)
                seenVals.insert(br.val)
                if !br.isStrict { allStrict = false }
                cases.append((br.val, br.bodyPc))
                usedTmpCond.append((br.tmp, br.cond))
                curNextPc = br.nextPc
            }
            guard cases.count >= 3, let elseIdx = pcToInstIdx[curNextPc] else { continue }

            // Verify tmp/cond registers are dead at every case body entry and at elsePc.
            var deadOk = true
            for k in 0..<cases.count {
                guard let bIdx = pcToInstIdx[cases[k].bodyPc] else { deadOk = false; break }
                let (t, c) = usedTmpCond[k]
                if liveness.liveIn[bIdx].contains(t) || liveness.liveIn[bIdx].contains(c) {
                    deadOk = false
                    break
                }
            }
            if deadOk {
                for (t, c) in usedTmpCond {
                    if liveness.liveIn[elseIdx].contains(t) || liveness.liveIn[elseIdx].contains(c) {
                        deadOk = false
                        break
                    }
                }
            }
            guard deadOk else { continue }

            for c in cases { labelPcs.insert(c.bodyPc) }
            labelPcs.insert(curNextPc)
            coveredStarts.formUnion(visitedTests)
            result[startPc] = IntIfElseChain(
                startPc: startPc,
                elsePc: curNextPc,
                discReg: first.disc,
                allStrictEq: allStrict,
                cases: cases
            )
        }
        return result
    }

    private static func emitIntIfElseChain(_ sw: IntIfElseChain, into out: inout String) {
        out += "    /* Integer if/else-if switch (\(sw.cases.count) cases) @pc \(sw.startPc) -> else \(sw.elsePc) */\n"
        out += "    if (__builtin_expect(ch_is_number(r\(sw.discReg)), 1)) {\n"
        out += "        double _swd = ch_u64_to_f64(r\(sw.discReg));\n"
        out += "        int64_t _swi = (_swd >= -2147483648.0 && _swd <= 2147483647.0) ? (int64_t)_swd : INT64_MIN;\n"
        out += "        if (__builtin_expect((double)_swi == _swd, 1)) {\n"
        out += "            switch (_swi) {\n"
        for c in sw.cases {
            out += "                case \(c.val): goto L_pc_\(c.bodyPc);\n"
        }
        out += "                default: goto L_pc_\(sw.elsePc);\n"
        out += "            }\n"
        out += "        }\n"
        out += "        goto L_pc_\(sw.elsePc);\n"
        out += "    }\n"
        if sw.allStrictEq {
            out += "    goto L_pc_\(sw.elsePc);\n"
        }
    }

    struct StrIfElseChain {
        let startPc: Int
        let elsePc: Int
        let discReg: Int
        let cases: [StringSwitchCase]
    }

    private static func detectStrIfElseChains(
        insts: [DecodedInst],
        strings: [String],
        pcToInstIdx: [Int: Int],
        liveness: LivenessInfo,
        blockedPcs: Set<Int>,
        labelPcs: inout Set<Int>
    ) -> [Int: StrIfElseChain] {
        var result: [Int: StrIfElseChain] = [:]
        var coveredStarts = Set<Int>()
        for i in 0..<insts.count {
            let startPc = insts[i].pc
            if blockedPcs.contains(startPc) || coveredStarts.contains(startPc) { continue }

            func parseBranch(_ idx: Int) -> (disc: Int, tmp: Int, cond: Int, bytes: [UInt8], bodyPc: Int, nextPc: Int)? {
                guard idx + 2 < insts.count else { return nil }
                let i0 = insts[idx], i1 = insts[idx + 1], i2 = insts[idx + 2]
                guard i0.op == UInt32(CH_OP_LOAD_STR.rawValue),
                      i1.op == UInt32(CH_OP_STRICT_EQ.rawValue),
                      i2.op == UInt32(CH_OP_JMP_FALSE.rawValue),
                      i0.bx < strings.count,
                      i2.a == i1.a,
                      i2.sbx > 0,
                      !labelPcs.contains(i1.pc),
                      !labelPcs.contains(i2.pc) else {
                    return nil
                }
                let tmp = i0.a
                let disc: Int
                if i1.b == tmp && i1.c != tmp {
                    disc = i1.c
                } else if i1.c == tmp && i1.b != tmp {
                    disc = i1.b
                } else {
                    return nil
                }
                guard i1.a != disc && i1.a != tmp else { return nil }
                let bytes = Array(strings[i0.bx].utf8)
                guard !containsLoneSurrogateSentinel(bytes) else { return nil }
                let bodyPc = i2.pc + i2.len
                let nextPc = i2.pc + 1 + i2.sbx
                guard nextPc > bodyPc else { return nil }
                return (disc, tmp, i1.a, bytes, bodyPc, nextPc)
            }

            guard let first = parseBranch(i) else { continue }
            var cases: [StringSwitchCase] = [
                StringSwitchCase(bytes: first.bytes, hash: fnv1a32Bytes(first.bytes), targetPc: first.bodyPc)
            ]
            var usedTmpCond: [(tmp: Int, cond: Int)] = [(first.tmp, first.cond)]
            var seenBytes = Set<[UInt8]>([first.bytes])
            var visitedTests = Set<Int>([startPc])
            var curNextPc = first.nextPc
            while let nextIdx = pcToInstIdx[curNextPc],
                  !blockedPcs.contains(curNextPc),
                  !visitedTests.contains(curNextPc),
                  let br = parseBranch(nextIdx),
                  br.disc == first.disc,
                  !seenBytes.contains(br.bytes) {
                visitedTests.insert(curNextPc)
                seenBytes.insert(br.bytes)
                cases.append(StringSwitchCase(bytes: br.bytes, hash: fnv1a32Bytes(br.bytes), targetPc: br.bodyPc))
                usedTmpCond.append((br.tmp, br.cond))
                curNextPc = br.nextPc
            }
            guard cases.count >= 4, let elseIdx = pcToInstIdx[curNextPc] else { continue }

            var deadOk = true
            for k in 0..<cases.count {
                guard let bIdx = pcToInstIdx[cases[k].targetPc] else { deadOk = false; break }
                let (t, c) = usedTmpCond[k]
                if liveness.liveIn[bIdx].contains(t) || liveness.liveIn[bIdx].contains(c) {
                    deadOk = false
                    break
                }
            }
            if deadOk {
                for (t, c) in usedTmpCond {
                    if liveness.liveIn[elseIdx].contains(t) || liveness.liveIn[elseIdx].contains(c) {
                        deadOk = false
                        break
                    }
                }
            }
            guard deadOk else { continue }

            for c in cases { labelPcs.insert(c.targetPc) }
            labelPcs.insert(curNextPc)
            coveredStarts.formUnion(visitedTests)
            result[startPc] = StrIfElseChain(
                startPc: startPc,
                elsePc: curNextPc,
                discReg: first.disc,
                cases: cases
            )
        }
        return result
    }

    private static func emitStrIfElseChain(_ sw: StrIfElseChain, into out: inout String) {
        let tmp = StringSwitchChain(
            startPc: sw.startPc,
            endPc: sw.elsePc,
            discReg: sw.discReg,
            tmpReg: 0,
            condReg: 0,
            cases: sw.cases
        )
        emitStringSwitchChain(tmp, into: &out)
        out += "    goto L_pc_\(sw.elsePc);\n"
    }

    // MARK: - Fused Array Iterator Step Detection (for..of / destructuring)

    struct FusedIterStep {
        let callPc: Int
        let endPc: Int
        let exitPc: Int
        let sReg: Int
        let calleeReg: Int
        let doneReg: Int
        let notReg: Int?
        let valReg: Int
    }

    private static func detectFusedIterSteps(
        insts: [DecodedInst],
        atoms: [String],
        codeCount: Int,
        pcToInstIdx: [Int: Int],
        catchPcs: Set<Int>,
        labelPcs: inout Set<Int>
    ) -> [Int: FusedIterStep] {
        guard let doneAtom = atoms.firstIndex(of: "done"),
              let valueAtom = atoms.firstIndex(of: "value") else {
            return [:]
        }
        var result: [Int: FusedIterStep] = [:]
        var i = 0
        while i + 3 < insts.count {
            let i0 = insts[i]
            guard i0.op == UInt32(CH_OP_CALL.rawValue), i0.c == 2, i0.b <= 252 else {
                i += 1
                continue
            }
            let sReg = i0.a
            let i1 = insts[i + 1]
            guard i1.op == UInt32(CH_OP_GET_PROP.rawValue),
                  i1.b == sReg, i1.a != sReg,
                  Int(i1.extAtom) == doneAtom,
                  !labelPcs.contains(i1.pc), !catchPcs.contains(i1.pc) else {
                i += 1
                continue
            }
            let doneReg = i1.a
            let i2 = insts[i + 2]
            guard !labelPcs.contains(i2.pc), !catchPcs.contains(i2.pc) else {
                i += 1
                continue
            }
            var notReg: Int? = nil
            let exitPc: Int
            let q: Int
            if i2.op == UInt32(CH_OP_JMP_TRUE.rawValue), i2.a == doneReg {
                exitPc = i2.pc + 1 + i2.sbx
                q = i + 3
            } else if i2.op == UInt32(CH_OP_NOT.rawValue), i2.b == doneReg, i2.a != sReg,
                      i + 3 < insts.count {
                let i3 = insts[i + 3]
                guard i3.op == UInt32(CH_OP_JMP_FALSE.rawValue), i3.a == i2.a,
                      !labelPcs.contains(i3.pc), !catchPcs.contains(i3.pc) else {
                    i += 1
                    continue
                }
                notReg = i2.a
                exitPc = i3.pc + 1 + i3.sbx
                q = i + 4
            } else {
                i += 1
                continue
            }
            guard q < insts.count else { i += 1; continue }
            let iv = insts[q]
            guard iv.op == UInt32(CH_OP_GET_PROP.rawValue),
                  iv.b == sReg,
                  Int(iv.extAtom) == valueAtom,
                  !labelPcs.contains(iv.pc), !catchPcs.contains(iv.pc) else {
                i += 1
                continue
            }
            let endPc = iv.pc + iv.len
            guard endPc < codeCount, pcToInstIdx[exitPc] != nil, pcToInstIdx[endPc] != nil else {
                i += 1
                continue
            }
            labelPcs.insert(exitPc)
            labelPcs.insert(endPc)
            result[i0.pc] = FusedIterStep(
                callPc: i0.pc,
                endPc: endPc,
                exitPc: exitPc,
                sReg: sReg,
                calleeReg: i0.b,
                doneReg: doneReg,
                notReg: notReg,
                valReg: iv.a
            )
            i = q + 1
        }
        return result
    }

    /// A `for...of` loop whose fused step has the form that the compiler emits:
    /// `MOVE c, h; MOVE c+1, it; MOVE c+2, nx; CALL s, c, 2; GET_PROP d, s, "done"; JMP_TRUE d, exit;
    /// GET_PROP v, s, "value"; ENTER_TRY; [MOVE x, v]`.
    struct ForOfLoop {
        let stepPc: Int
        /// The register that keeps the iterator during the loop.
        let iterReg: Int
        /// The first instruction of the body, after the ENTER_TRY and the MOVE.
        let bodyPc: Int
        /// The registers that get the value.
        let valueRegs: [Int]
        /// The C variable with the CH_FOR_OF_* state of the loop.
        var state: String { "_forOf_\(stepPc)" }
    }

    /// The `for...of` loops of the function by the pc of their step, and by the pc of each LEAVE_TRY that ends the
    /// body (also for a `continue`): the next step runs there, inside the `try` block.
    /// @ref LLP 0003#for-of-loops-in-the-interpreter -- why the step at the end of the body needs no check of `next`
    private static func detectForOfLoops(
        insts: [DecodedInst],
        steps: [Int: FusedIterStep],
        pcToInstIdx: [Int: Int],
        labelPcs: inout Set<Int>
    ) -> (byStepPc: [Int: ForOfLoop], byEndPc: [Int: ForOfLoop]) {
        var byHeadPc: [Int: ForOfLoop] = [:]
        for (stepPc, step) in steps {
            guard step.notReg == nil, let ci = pcToInstIdx[stepPc], ci >= 3,
                  let ti = pcToInstIdx[step.endPc], ti + 1 < insts.count,
                  insts[ti].op == UInt32(CH_OP_ENTER_TRY.rawValue) else { continue }
            let moves = insts[(ci - 3)..<ci]
            guard moves.allSatisfy({ $0.op == UInt32(CH_OP_MOVE.rawValue) }),
                  zip(moves, 0...).allSatisfy({ $0.a == step.calleeReg + $1 }) else { continue }
            let iterReg = insts[ci - 2].b
            let first = insts[ti + 1]
            let copies = first.op == UInt32(CH_OP_MOVE.rawValue) && first.b == step.valReg && !labelPcs.contains(first.pc)
            let bodyPc = copies ? first.pc + first.len : first.pc
            guard iterReg != step.sReg, iterReg != step.valReg, !copies || first.a != iterReg, pcToInstIdx[bodyPc] != nil else { continue }
            byHeadPc[insts[ci - 3].pc] = ForOfLoop(
                stepPc: stepPc,
                iterReg: iterReg,
                bodyPc: bodyPc,
                valueRegs: copies ? [step.valReg, first.a] : [step.valReg]
            )
        }
        var byStepPc: [Int: ForOfLoop] = [:]
        var byEndPc: [Int: ForOfLoop] = [:]
        guard !byHeadPc.isEmpty else { return (byStepPc, byEndPc) }
        for (leave, jump) in zip(insts, insts.dropFirst())
        where leave.op == UInt32(CH_OP_LEAVE_TRY.rawValue) && jump.op == UInt32(CH_OP_JMP.rawValue) {
            // A `continue` jumps to the JMP at the end of the body.
            var target = jump.pc + 1 + jump.sbx
            for _ in 0..<4 {
                guard target > leave.pc, let i = pcToInstIdx[target], insts[i].op == UInt32(CH_OP_JMP.rawValue) else { break }
                target = target + 1 + insts[i].sbx
            }
            guard target < leave.pc, let loop = byHeadPc[target], loop.bodyPc <= leave.pc else { continue }
            byStepPc[loop.stepPc] = loop
            byEndPc[leave.pc] = loop
            labelPcs.insert(loop.bodyPc)
        }
        return (byStepPc, byEndPc)
    }

    /// The next step of a `for...of` loop at the end of its body. When the step at the start of the loop must
    /// run, the code after this one leaves the `try` block and goes there.
    private static func emitForOfNext(_ loop: ForOfLoop, step: FusedIterStep, compact: Bool, into out: inout String) {
        let next = "vm->aotHelpers->forOfNext(vm, r\(loop.iterReg), \(loop.state))"
        out += "    if (__builtin_expect(\(loop.state) != CH_FOR_OF_NONE, 1)) {\n"
        out += "        const uint64_t _iv = \(compact ? next : "\(loop.state) == CH_FOR_OF_ARRAY ? ch_aot_for_of_array(vm, cage, r\(loop.iterReg)) : \(next)");\n"
        out += "        if (__builtin_expect(_iv != CH_FOR_OF_STOP, 1)) {\n"
        out += "            r\(step.sReg) = CH_ETAG_UNDEFINED;\n"
        out += "            if (__builtin_expect(_iv == CH_FOR_OF_DONE, 0)) {\n"
        out += "                r\(step.doneReg) = CH_ETAG_TRUE;\n"
        out += "                if (fp->tryDepth > 0) fp->tryDepth--;\n"
        out += "                goto L_pc_\(step.exitPc);\n"
        out += "            }\n"
        out += "            r\(step.doneReg) = CH_ETAG_FALSE;\n"
        for r in loop.valueRegs { out += "            r\(r) = _iv;\n" }
        out += "            goto L_pc_\(loop.bodyPc);\n"
        out += "        }\n"
        out += "    }\n"
    }

    private static func emitFusedIterStep(_ fis: FusedIterStep, loop: ForOfLoop?, into out: inout String) {
        out += "    /* Fused array iterator step (zero allocation, zero spill) @pc \(fis.callPc) -> \(fis.endPc) */\n"
        out += "    {\n"
        out += "        uint64_t _iv = CH_ETAG_UNDEFINED;\n"
        out += "        int _ir = ch_aot_array_iter_step(vm, r\(fis.calleeReg), r\(fis.calleeReg + 1), r\(fis.calleeReg + 2), &_iv);\n"
        if let loop { out += "        \(loop.state) = CH_FOR_OF_NONE;\n" }
        out += "        if (__builtin_expect(_ir >= 0, 1)) {\n"
        out += "            r\(fis.sReg) = CH_ETAG_UNDEFINED;\n"
        out += "            r\(fis.doneReg) = _ir != 0 ? CH_ETAG_TRUE : CH_ETAG_FALSE;\n"
        if let nr = fis.notReg {
            out += "            r\(nr) = _ir != 0 ? CH_ETAG_FALSE : CH_ETAG_TRUE;\n"
        }
        out += "            if (_ir != 0) goto L_pc_\(fis.exitPc);\n"
        if let loop { out += "            \(loop.state) = ch_aot_for_of_state(vm, cage, r\(loop.iterReg));\n" }
        out += "            r\(fis.valReg) = _iv;\n"
        out += "            goto L_pc_\(fis.endPc);\n"
        out += "        }\n"
        out += "    }\n"
    }

    // MARK: - Fused Object & Array Literal Allocation

    struct FusedField {
        let compute: [DecodedInst]
        let valReg: Int
        let icIdx: UInt32 // unused for arrays
    }

    enum FusedLiteral {
        case object(startPc: Int, endPc: Int, objReg: Int, inlineCap: Int, fields: [FusedField])
        case doubleArray(startPc: Int, endPc: Int, arrReg: Int, cap: Int, elems: [FusedField])
        case svArray(startPc: Int, endPc: Int, arrReg: Int, cap: Int, elems: [FusedField])
        case closure(startPc: Int, endPc: Int, dstReg: Int, bx: Int, localFnId: Int, flags: UInt8, upvals: [(slot: Int, srcReg: Int)])
    }

    private static func isPureTempValOp(_ op: UInt32) -> Bool {
        switch op {
        case UInt32(CH_OP_LOAD_CONST.rawValue), UInt32(CH_OP_LOAD_INT.rawValue),
             UInt32(CH_OP_LOAD_IMM.rawValue), UInt32(CH_OP_LOAD_STR.rawValue),
             UInt32(CH_OP_MOVE.rawValue), UInt32(CH_OP_ADD.rawValue),
             UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue),
             UInt32(CH_OP_BIT_AND.rawValue), UInt32(CH_OP_BIT_OR.rawValue),
             UInt32(CH_OP_BIT_XOR.rawValue),
             UInt32(CH_OP_GET_UPVAL.rawValue), UInt32(CH_OP_LOAD_CELL.rawValue):
            return true
        default:
            return false
        }
    }

    /// `closureTarget` gives the function for the operand of a NEW_CLOSURE in `insts`.
    private static func detectFusedLiterals(insts: [DecodedInst], module: BytecodeModule, closureTarget: (Int) -> Int, labelPcs: inout Set<Int>) -> [Int: FusedLiteral] {
        var result: [Int: FusedLiteral] = [:]
        var i = 0
        while i < insts.count {
            let ins = insts[i]
            if ins.op == UInt32(CH_OP_NEW_OBJECT.rawValue) {
                let objReg = ins.a
                let cap = ins.b == 0 ? 4 : max(ins.b, 2)
                var fields: [FusedField] = []
                var curCompute: [DecodedInst] = []
                var j = i + 1
                var endPc = ins.pc + ins.len
                while j < insts.count && fields.count < 8 {
                    let nxt = insts[j]
                    if labelPcs.contains(nxt.pc) { break }
                    if nxt.op == UInt32(CH_OP_SET_PROP.rawValue) && nxt.a == objReg && nxt.b != objReg {
                        fields.append(FusedField(compute: curCompute, valReg: nxt.b, icIdx: nxt.extIC))
                        curCompute.removeAll()
                        endPc = nxt.pc + nxt.len
                        j += 1
                    } else if isPureTempValOp(nxt.op) && nxt.a > objReg && curCompute.count < 8 {
                        curCompute.append(nxt)
                        j += 1
                    } else {
                        break
                    }
                }
                if fields.count >= 2 && fields.count <= cap {
                    labelPcs.insert(endPc)
                    result[ins.pc] = .object(startPc: ins.pc, endPc: endPc, objReg: objReg, inlineCap: cap, fields: fields)
                    i = j
                    continue
                }
            } else if ins.op == UInt32(CH_OP_NEW_ARRAY.rawValue) && (ins.c == Int(CH_ELEM_PACKED_DOUBLE) || ins.c == Int(CH_ELEM_PACKED_SV)) {
                let arrReg = ins.a
                let cap = max(ins.b, 4)
                let isDouble = ins.c == Int(CH_ELEM_PACKED_DOUBLE)
                var elems: [FusedField] = []
                var curCompute: [DecodedInst] = []
                var j = i + 1
                var endPc = ins.pc + ins.len
                while j < insts.count && elems.count < 16 {
                    let nxt = insts[j]
                    if labelPcs.contains(nxt.pc) { break }
                    if nxt.op == UInt32(CH_OP_ARRAY_PUSH.rawValue) && nxt.a == arrReg {
                        elems.append(FusedField(compute: curCompute, valReg: nxt.b, icIdx: 0))
                        curCompute.removeAll()
                        endPc = nxt.pc + nxt.len
                        j += 1
                    } else if isPureTempValOp(nxt.op) && nxt.a > arrReg && curCompute.count < 6 {
                        curCompute.append(nxt)
                        j += 1
                    } else {
                        break
                    }
                }
                if elems.count >= 2 && elems.count <= cap {
                    labelPcs.insert(endPc)
                    result[ins.pc] = isDouble
                        ? .doubleArray(startPc: ins.pc, endPc: endPc, arrReg: arrReg, cap: cap, elems: elems)
                        : .svArray(startPc: ins.pc, endPc: endPc, arrReg: arrReg, cap: cap, elems: elems)
                    i = j
                    continue
                }
            } else if ins.op == UInt32(CH_OP_NEW_CLOSURE.rawValue) {
                let dstReg = ins.a
                let localFnId = closureTarget(ins.bx)
                var upvals: [(slot: Int, srcReg: Int)] = []
                var j = i + 1
                var endPc = ins.pc + ins.len
                while j < insts.count && upvals.count < 8 {
                    let nxt = insts[j]
                    if labelPcs.contains(nxt.pc) { break }
                    if nxt.op == UInt32(CH_OP_SET_CL_UPVAL.rawValue) && nxt.a == dstReg && nxt.b == upvals.count {
                        upvals.append((slot: nxt.b, srcReg: nxt.c))
                        endPc = nxt.pc + nxt.len
                        j += 1
                    } else {
                        break
                    }
                }
                // Only when the instructions above set all upvalues: the cell gets room for no others.
                if !upvals.isEmpty, module.functions.indices.contains(localFnId), upvals.count == Int(module.functions[localFnId].numUpvalues) {
                    let targetFn = module.functions[localFnId]
                    var clFlags: UInt8 = 0
                    if targetFn.isClassConstructor { clFlags |= UInt8(CH_FLAG_CLASS_CTOR) }
                    if targetFn.isNonConstructor { clFlags |= UInt8(CH_FLAG_NON_CTOR) }
                    labelPcs.insert(endPc)
                    result[ins.pc] = .closure(startPc: ins.pc, endPc: endPc, dstReg: dstReg, bx: ins.bx, localFnId: localFnId, flags: clFlags, upvals: upvals)
                    i = j
                    continue
                }
            }
            i += 1
        }
        return result
    }

    private static func emitTempCompute(_ ins: DecodedInst, into out: inout String, indent: String) {
        let a = ins.a, b = ins.b, c = ins.c
        switch ins.op {
        case UInt32(CH_OP_LOAD_CONST.rawValue):
            out += "\(indent)r\(a) = ch_f64_to_u64(consts[\(ins.bx)]);\n"
        case UInt32(CH_OP_LOAD_INT.rawValue):
            out += "\(indent)r\(a) = ch_f64_to_u64((double)\(ins.sbx));\n"
        case UInt32(CH_OP_LOAD_IMM.rawValue):
            let tag = b == 1 ? "CH_ETAG_NULL" : (b == 2 ? "CH_ETAG_FALSE" : (b == 3 ? "CH_ETAG_TRUE" : (b == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
            out += "\(indent)r\(a) = \(tag);\n"
        case UInt32(CH_OP_LOAD_STR.rawValue):
            out += "\(indent)if (__builtin_expect(fm->strPool == NULL || \(ins.bx)u >= fm->numStrings || fm->strPool[\(ins.bx)] == 0u, 0)) break;\n"
            out += "\(indent)r\(a) = fm->strPool[\(ins.bx)];\n"
        case UInt32(CH_OP_MOVE.rawValue):
            if a != b { out += "\(indent)r\(a) = r\(b);\n" }
        case UInt32(CH_OP_ADD.rawValue):
            out += "\(indent)if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) break;\n"
            out += "\(indent)r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) + ch_u64_to_f64(r\(c)));\n"
        case UInt32(CH_OP_SUB.rawValue):
            out += "\(indent)if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) break;\n"
            out += "\(indent)r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) - ch_u64_to_f64(r\(c)));\n"
        case UInt32(CH_OP_MUL.rawValue):
            out += "\(indent)if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) break;\n"
            out += "\(indent)r\(a) = ch_f64_to_u64(ch_u64_to_f64(r\(b)) * ch_u64_to_f64(r\(c)));\n"
        case UInt32(CH_OP_BIT_AND.rawValue):
            out += "\(indent)if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) break;\n"
            out += "\(indent)r\(a) = ch_f64_to_u64((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) & ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
        case UInt32(CH_OP_BIT_OR.rawValue):
            out += "\(indent)if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) break;\n"
            out += "\(indent)r\(a) = ch_f64_to_u64((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) | ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
        case UInt32(CH_OP_BIT_XOR.rawValue):
            out += "\(indent)if (__builtin_expect(!ch_is_number(r\(b)) || !ch_is_number(r\(c)), 0)) break;\n"
            out += "\(indent)r\(a) = ch_f64_to_u64((double)(ch_f64_to_i32(ch_u64_to_f64(r\(b))) ^ ch_f64_to_i32(ch_u64_to_f64(r\(c)))));\n"
        case UInt32(CH_OP_GET_UPVAL.rawValue):
            out += "\(indent){ uint32_t _usv; memcpy(&_usv, cage + _curClOff + sizeof(ChClosureCell) + (size_t)\(b)u * 4u, 4); r\(a) = ch_unpack_sv(cage, _usv); }\n"
        case UInt32(CH_OP_LOAD_CELL.rawValue):
            out += "\(indent){ uint32_t _csv; memcpy(&_csv, cage + ch_as_ptr(r\(b)) + offsetof(ChUpvalCell, slot), 4); if (__builtin_expect(_csv == CH_SV_EMPTY, 0)) break; r\(a) = ch_unpack_sv(cage, _csv); }\n"
        default:
            out += "\(indent)break;\n"
        }
    }

    /// If a fused field computes a compile-time constant SMI or immediate, return its packed `SmallValue` C literal.
    private static func constantPackedSV(_ field: FusedField) -> String? {
        guard field.compute.count == 1, let ins = field.compute.first, ins.a == field.valReg else { return nil }
        if ins.op == UInt32(CH_OP_LOAD_INT.rawValue) {
            let sv = (UInt32(bitPattern: Int32(ins.sbx)) << 3) | CH_STAG_SMI
            return "\(sv)u"
        }
        if ins.op == UInt32(CH_OP_LOAD_IMM.rawValue) {
            switch ins.b {
            case 1: return "CH_SV_NULL"
            case 2: return "CH_SV_FALSE"
            case 3: return "CH_SV_TRUE"
            case 4: return "CH_SV_EMPTY"
            default: return "CH_SV_UNDEFINED"
            }
        }
        return nil
    }

    private static func emitFusedLiteral(_ fused: FusedLiteral, curFnId: Int, linked: Bool, into out: inout String) {
        switch fused {
        case .object(let startPc, let endPc, let objReg, let cap, let fields):
            let k = fields.count
            let constSVs = fields.map { constantPackedSV($0) }
            let hasDyn = constSVs.contains { $0 == nil }
            out += "    /* Fused object literal (\(k) properties) @pc \(startPc) -> \(endPc) */\n"
            out += "    do {\n"
            out += "        if (__builtin_expect(vm->gcStress != 0, 0)) break;\n"
            out += "        uint32_t _addKe = (vm->picEpoch << 8) | CH_PIC_ADD_INLINE;\n"
            out += "        uint32_t _curSh = 0;\n"
            for (idx, f) in fields.enumerated() {
                out += "        const ChPicEntry *_fe\(idx) = &ics[\(f.icIdx)].entries[0];\n"
                out += "        if (__builtin_expect(_fe\(idx)->kindEpoch != _addKe || _fe\(idx)->shapeId != _curSh || _fe\(idx)->slot != \(idx)u, 0)) break;\n"
                out += "        _curSh = _fe\(idx)->aux;\n"
            }
            out += "        uint64_t _fvals[\(k)]; (void)_fvals;\n"
            for (idx, f) in fields.enumerated() where constSVs[idx] == nil {
                for ins in f.compute {
                    emitTempCompute(ins, into: &out, indent: "        ")
                }
                out += "        _fvals[\(idx)] = r\(f.valReg);\n"
            }
            out += "        uint32_t _savedN = vm->nurseryPtr;\n"
            out += "        uint32_t _svs[\(k)];\n"
            if hasDyn {
                out += "        int _packOk = 1;\n"
            }
            for idx in 0..<k {
                if let cSv = constSVs[idx] {
                    out += "        _svs[\(idx)] = \(cSv);\n"
                } else {
                    out += "        if (__builtin_expect(!ch_try_pack_sv_fast(vm, _fvals[\(idx)], &_svs[\(idx)]), 0)) { _packOk = 0; }\n"
                }
            }
            if hasDyn {
                out += "        if (__builtin_expect(!_packOk, 0)) { vm->nurseryPtr = _savedN; break; }\n"
            }
            out += "        uint32_t _sz = (uint32_t)(((sizeof(ChObjectCell) + (size_t)\(cap)u * 4u) + 7u) & ~7u);\n"
            out += "        uint32_t _off = vm->nurseryPtr;\n"
            out += "        uint32_t _next = _off + _sz;\n"
            out += "        if (__builtin_expect(_next > vm->nurseryEnd || _next < _off, 0)) { vm->nurseryPtr = _savedN; break; }\n"
            out += "        vm->nurseryPtr = _next;\n"
            out += "        uint8_t *_dst = cage + _off;\n"
            out += "        ChObjectCell _cell = { { CH_CELL_OBJECT, vm->allocFlags, \(cap)u, _curSh }, 0, vm->objectProto };\n"
            out += "        memcpy(_dst, &_cell, sizeof(_cell));\n"
            out += "        uint8_t *_slots = _dst + sizeof(ChObjectCell);\n"
            out += "        memcpy(_slots, _svs, \(k * 4)u);\n"
            if cap > k {
                out += "        uint32_t _uSv = CH_SV_UNDEFINED;\n"
                for u in k..<cap {
                    out += "        memcpy(_slots + \(u * 4)u, &_uSv, 4);\n"
                }
            }
            out += "        r\(objReg) = CH_PTAG_OBJECT | (uint64_t)_off;\n"
            out += "        goto L_pc_\(endPc);\n"
            out += "    } while (0);\n"

        case .doubleArray(let startPc, let endPc, let arrReg, let cap, let elems):
            let k = elems.count
            out += "    /* Fused PackedDouble array literal (\(k) elements) @pc \(startPc) -> \(endPc) */\n"
            out += "    do {\n"
            out += "        if (__builtin_expect(vm->gcStress != 0, 0)) break;\n"
            out += "        double _vals[\(k)];\n"
            for (idx, e) in elems.enumerated() {
                for ins in e.compute {
                    emitTempCompute(ins, into: &out, indent: "        ")
                }
                out += "        if (__builtin_expect(!ch_is_number(r\(e.valReg)), 0)) break;\n"
                out += "        _vals[\(idx)] = ch_u64_to_f64(r\(e.valReg));\n"
            }
            out += "        uint32_t _stSz = (uint32_t)(((sizeof(ChDoubleArrayCell) + (size_t)\(cap)u * 8u) + 7u) & ~7u);\n"
            out += "        uint32_t _arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);\n"
            out += "        uint32_t _stOff = vm->nurseryPtr;\n"
            out += "        uint32_t _arrOff = _stOff + _stSz;\n"
            out += "        uint32_t _next = _arrOff + _arrSz;\n"
            out += "        if (__builtin_expect(_next > vm->nurseryEnd, 0)) break;\n"
            out += "        vm->nurseryPtr = _next;\n"
            out += "        uint8_t _aFlags = vm->allocFlags;\n"
            out += "        ChDoubleArrayCell _da = { { CH_CELL_DOUBLE_ARRAY, _aFlags, 0, \(cap)u }, \(k)u, 0 };\n"
            out += "        memcpy(cage + _stOff, &_da, sizeof(_da));\n"
            out += "        memcpy(cage + _stOff + sizeof(ChDoubleArrayCell), _vals, \(k * 8)u);\n"
            out += "        ChArrayCell _ac = { { CH_CELL_ARRAY, _aFlags, CH_ELEM_PACKED_DOUBLE, \(k)u }, _stOff, vm->arrayProto };\n"
            out += "        memcpy(cage + _arrOff, &_ac, sizeof(_ac));\n"
            out += "        r\(arrReg) = CH_PTAG_OBJECT | (uint64_t)_arrOff;\n"
            out += "        goto L_pc_\(endPc);\n"
            out += "    } while (0);\n"

        case .svArray(let startPc, let endPc, let arrReg, let cap, let elems):
            let k = elems.count
            let constSVs = elems.map { constantPackedSV($0) }
            let hasDyn = constSVs.contains { $0 == nil }
            out += "    /* Fused PackedSV array literal (\(k) elements) @pc \(startPc) -> \(endPc) */\n"
            out += "    do {\n"
            out += "        if (__builtin_expect(vm->gcStress != 0, 0)) break;\n"
            out += "        uint64_t _fvals[\(k)]; (void)_fvals;\n"
            for (idx, e) in elems.enumerated() where constSVs[idx] == nil {
                for ins in e.compute {
                    emitTempCompute(ins, into: &out, indent: "        ")
                }
                out += "        _fvals[\(idx)] = r\(e.valReg);\n"
            }
            out += "        uint32_t _savedN = vm->nurseryPtr;\n"
            out += "        uint32_t _svs[\(k)];\n"
            if hasDyn {
                out += "        int _packOk = 1;\n"
            }
            for idx in 0..<k {
                if let cSv = constSVs[idx] {
                    out += "        _svs[\(idx)] = \(cSv);\n"
                } else {
                    out += "        if (__builtin_expect(!ch_try_pack_sv_fast(vm, _fvals[\(idx)], &_svs[\(idx)]), 0)) { _packOk = 0; }\n"
                }
            }
            if hasDyn {
                out += "        if (__builtin_expect(!_packOk, 0)) { vm->nurseryPtr = _savedN; break; }\n"
            }
            out += "        uint32_t _stSz = (uint32_t)(((sizeof(ChSmallValueArrayCell) + (size_t)\(cap)u * 4u) + 7u) & ~7u);\n"
            out += "        uint32_t _arrSz = (uint32_t)((sizeof(ChArrayCell) + 7u) & ~7u);\n"
            out += "        uint32_t _stOff = vm->nurseryPtr;\n"
            out += "        uint32_t _arrOff = _stOff + _stSz;\n"
            out += "        uint32_t _next = _arrOff + _arrSz;\n"
            out += "        if (__builtin_expect(_next > vm->nurseryEnd || _next < _stOff, 0)) { vm->nurseryPtr = _savedN; break; }\n"
            out += "        vm->nurseryPtr = _next;\n"
            out += "        uint8_t _aFlags = vm->allocFlags;\n"
            out += "        ChSmallValueArrayCell _sa = { { CH_CELL_SV_ARRAY, _aFlags, 0, \(cap)u }, \(k)u, 0 };\n"
            out += "        memcpy(cage + _stOff, &_sa, sizeof(_sa));\n"
            out += "        memcpy(cage + _stOff + sizeof(ChSmallValueArrayCell), _svs, \(k * 4)u);\n"
            out += "        ChArrayCell _ac = { { CH_CELL_ARRAY, _aFlags, CH_ELEM_PACKED_SV, \(k)u }, _stOff, vm->arrayProto };\n"
            out += "        memcpy(cage + _arrOff, &_ac, sizeof(_ac));\n"
            out += "        r\(arrReg) = CH_PTAG_OBJECT | (uint64_t)_arrOff;\n"
            out += "        goto L_pc_\(endPc);\n"
            out += "    } while (0);\n"

        case .closure(let startPc, let endPc, let dstReg, let bx, let localFnId, let clFlags, let upvals):
            let nuv = upvals.count
            out += "    /* Fused closure allocation (\(nuv) upvalues) @pc \(startPc) -> \(endPc) */\n"
            out += "    do {\n"
            out += "        if (__builtin_expect(vm->gcStress != 0, 0)) break;\n"
            if linked {
                out += "        uint32_t _gfn = ch_aot_closure_target(vm, _curFnId, \(bx)u);\n"
            } else {
                out += "        uint32_t _gfn = (_curFnId - \(curFnId)u) + \(localFnId)u;\n"
            }
            out += "        uint32_t _savedN = vm->nurseryPtr;\n"
            out += "        uint32_t _usvs[\(nuv)];\n"
            out += "        int _uok = 1;\n"
            // SET_CL_UPVAL runs after NEW_CLOSURE has written dstReg, so an upvalue read from dstReg
            // (`const f = () => f`) is the new closure itself; it is filled in once _off is known.
            for (idx, uv) in upvals.enumerated() where uv.srcReg != dstReg {
                out += "        if (__builtin_expect(!ch_try_pack_sv_fast(vm, r\(uv.srcReg), &_usvs[\(idx)]), 0)) { _uok = 0; }\n"
            }
            out += "        if (__builtin_expect(!_uok, 0)) { vm->nurseryPtr = _savedN; break; }\n"
            out += "        uint32_t _sz = (uint32_t)(((sizeof(ChClosureCell) + (size_t)\(nuv)u * 4u) + 7u) & ~7u);\n"
            out += "        uint32_t _off = vm->nurseryPtr;\n"
            out += "        uint32_t _next = _off + _sz;\n"
            out += "        if (__builtin_expect(_next > vm->nurseryEnd || _next < _off, 0)) { vm->nurseryPtr = _savedN; break; }\n"
            out += "        vm->nurseryPtr = _next;\n"
            for (idx, uv) in upvals.enumerated() where uv.srcReg == dstReg {
                out += "        _usvs[\(idx)] = _off | CH_STAG_CLOSURE;\n"
            }
            out += "        ChClosureCell _cl = { { CH_CELL_CLOSURE, (uint8_t)(\(clFlags)u | vm->allocFlags), \(nuv)u, _gfn }, 0, 0 };\n"
            out += "        memcpy(cage + _off, &_cl, sizeof(_cl));\n"
            out += "        memcpy(cage + _off + sizeof(ChClosureCell), _usvs, \(nuv * 4)u);\n"
            out += "        r\(dstReg) = CH_PTAG_CLOSURE | (uint64_t)_off;\n"
            out += "        goto L_pc_\(endPc);\n"
            out += "    } while (0);\n"
        }
    }

    // MARK: - Sunk-Result + Lazy-Arg Callsite Specialization

    private struct LazyStringArg {
        let paramIdx: Int
        let checkRegs: [Int] // registers that must be inline strings (len <= 65536) to safely skip concat
        let deadRegs: [Int]  // temp/arg registers produced by skipped concat that must be dead at exit
    }

    private enum SunkCallKind {
        case negatedSingleRead(valDstReg: Int, afterPc: Int)
        case guardedMultiRead(bodyInsts: [DecodedInst], joinPc: Int)
    }

    private struct SunkCallSite {
        let startPc: Int
        let calleeReg: Int
        let hasExplicitThis: Bool
        let argc: Int
        let resReg: Int
        let okAtomId: UInt32
        let valAtomId: UInt32
        let lazyArg: LazyStringArg?
        let kind: SunkCallKind
    }

    private static func detectSunkCallSites(
        insts: [DecodedInst],
        nregs: Int,
        inlineLeaves: [InlineLeafSpec],
        sunkLoops: [SunkObjLoopSpec],
        labelPcs: inout Set<Int>
    ) -> [Int: SunkCallSite] {
        var pcToIdx: [Int: Int] = [:]
        for (i, ins) in insts.enumerated() { pcToIdx[ins.pc] = i }
        let liveAtPc = AllocLoopOpt.computeLiveness(insts: insts, pcToIdx: pcToIdx, nregs: nregs)

        func isLive(_ r: Int, atPc pc: Int) -> Bool {
            guard r >= 0 && r < 32 else { return true }
            return ((liveAtPc[pc] ?? 0) & (UInt32(1) << r)) != 0
        }

        var result: [Int: SunkCallSite] = [:]
        var i = 0
        while i < insts.count {
            let callIns = insts[i]
            let isCall = callIns.op == UInt32(CH_OP_CALL.rawValue)
            let isCallThis = callIns.op == UInt32(CH_OP_CALL_THIS.rawValue)
            guard isCall || isCallThis else { i += 1; continue }

            let calleeReg = callIns.b
            let argc = callIns.c
            let resReg = callIns.a
            let argBase = isCallThis ? (calleeReg + 2) : (calleeReg + 1)

            // Must have at least one eligible sunk leaf or sunk loop for this argc
            let hasCandidate = inlineLeaves.contains { $0.supportsSunkFastPath && $0.numParams == argc } ||
                               sunkLoops.contains { $0.numParams == argc }
            guard hasCandidate, i + 2 < insts.count else { i += 1; continue }

            // Next instruction must be GET_PROP rOk, resReg, okAtom
            let getOk = insts[i + 1]
            guard getOk.op == UInt32(CH_OP_GET_PROP.rawValue),
                  getOk.b == resReg,
                  !labelPcs.contains(getOk.pc) else { i += 1; continue }
            let okReg = getOk.a
            let okAtomId = getOk.extAtom

            // Optional lazy string concat right before callIns
            func matchLazyArg(exitPc: Int, forbiddenLive: Set<Int>) -> (startPc: Int, lazy: LazyStringArg?) {
                // Pattern A: LOAD_STR rDot + ADD rTmp, rPrefix, rDot + ADD rArgP, rTmp, rKey
                if i >= 3 {
                    let s0 = insts[i - 3], s1 = insts[i - 2], s2 = insts[i - 1]
                    if !labelPcs.contains(s1.pc) && !labelPcs.contains(s2.pc) && !labelPcs.contains(callIns.pc),
                       s0.op == UInt32(CH_OP_LOAD_STR.rawValue),
                       s1.op == UInt32(CH_OP_ADD.rawValue), s1.c == s0.a,
                       s2.op == UInt32(CH_OP_ADD.rawValue), s2.b == s1.a,
                       s2.a >= argBase && s2.a < argBase + argc {
                        let pIdx = s2.a - argBase
                        let dead = [s0.a, s1.a, s2.a]
                        let okDead = dead.allSatisfy { !forbiddenLive.contains($0) && !isLive($0, atPc: exitPc) }
                        let touchesOther = dead.contains(calleeReg) || (isCallThis && dead.contains(calleeReg + 1)) ||
                            (0..<argc).contains { $0 != pIdx && dead.contains(argBase + $0) }
                        if okDead && !touchesOther {
                            return (s0.pc, LazyStringArg(paramIdx: pIdx, checkRegs: [s1.b, s2.c], deadRegs: dead))
                        }
                    }
                }
                // Pattern B: ADD rArgP, rPrefix, rKey
                if i >= 1 {
                    let s2 = insts[i - 1]
                    if !labelPcs.contains(callIns.pc),
                       s2.op == UInt32(CH_OP_ADD.rawValue),
                       s2.a >= argBase && s2.a < argBase + argc {
                        let pIdx = s2.a - argBase
                        let dead = [s2.a]
                        let okDead = !forbiddenLive.contains(s2.a) && !isLive(s2.a, atPc: exitPc)
                        let touchesOther = s2.a == calleeReg || (isCallThis && s2.a == calleeReg + 1)
                        if okDead && !touchesOther {
                            return (s2.pc, LazyStringArg(paramIdx: pIdx, checkRegs: [s2.b, s2.c], deadRegs: dead))
                        }
                    }
                }
                return (callIns.pc, nil)
            }

            // Kind 1: `if (!r.ok) return r; x = r.value;`
            var okTargetPc: Int? = nil
            var notReg: Int? = nil
            let n2 = insts[i + 2]
            if !labelPcs.contains(n2.pc),
               n2.op == UInt32(CH_OP_NOT.rawValue), n2.b == okReg,
               i + 3 < insts.count, !labelPcs.contains(insts[i + 3].pc),
               insts[i + 3].op == UInt32(CH_OP_JMP_FALSE.rawValue), insts[i + 3].a == n2.a {
                notReg = n2.a
                okTargetPc = insts[i + 3].pc + insts[i + 3].len + insts[i + 3].sbx
            } else if !labelPcs.contains(n2.pc),
                      n2.op == UInt32(CH_OP_JMP_TRUE.rawValue), n2.a == okReg {
                okTargetPc = n2.pc + n2.len + n2.sbx
            }

            if let okPc = okTargetPc,
               let okIdx = pcToIdx[okPc],
               okIdx > i + 2,
               insts[okIdx].op == UInt32(CH_OP_GET_PROP.rawValue),
               insts[okIdx].b == resReg {
                let getVal = insts[okIdx]
                let valDst = getVal.a
                let afterPc = getVal.pc + getVal.len
                let checkDead: [Int] = [resReg, okReg] + (notReg.map { [$0] } ?? [])
                let allDead = checkDead.allSatisfy { $0 == valDst || !isLive($0, atPc: afterPc) }
                if allDead {
                    let (startPc, lazy) = matchLazyArg(exitPc: afterPc, forbiddenLive: [valDst])
                    labelPcs.insert(afterPc)
                    result[startPc] = SunkCallSite(
                        startPc: startPc,
                        calleeReg: calleeReg,
                        hasExplicitThis: isCallThis,
                        argc: argc,
                        resReg: resReg,
                        okAtomId: okAtomId,
                        valAtomId: getVal.extAtom,
                        lazyArg: lazy,
                        kind: .negatedSingleRead(valDstReg: valDst, afterPc: afterPc)
                    )
                    i = okIdx + 1
                    continue
                }
            }

            // Kind 2: `if (r.ok) { ... r.value ... r.value ... }`
            if !labelPcs.contains(n2.pc),
               n2.op == UInt32(CH_OP_JMP_FALSE.rawValue),
               n2.a == okReg, n2.sbx > 0 {
                let joinPc = n2.pc + n2.len + n2.sbx
                if let joinIdx = pcToIdx[joinPc], joinIdx > i + 3, joinIdx - (i + 3) <= 16 {
                    var body: [DecodedInst] = []
                    var valAtom: UInt32? = nil
                    var valid = !isLive(resReg, atPc: joinPc) && !isLive(okReg, atPc: joinPc)
                    if valid {
                        for k in (i + 3)..<joinIdx {
                            let bIns = insts[k]
                            if labelPcs.contains(bIns.pc) { valid = false; break }
                            if bIns.a == resReg { valid = false; break }
                            switch bIns.op {
                            case UInt32(CH_OP_GET_PROP.rawValue):
                                if bIns.b == resReg {
                                    if let va = valAtom {
                                        if va != bIns.extAtom { valid = false }
                                    } else {
                                        valAtom = bIns.extAtom
                                    }
                                }
                            case UInt32(CH_OP_INC_REG.rawValue), UInt32(CH_OP_DEC_REG.rawValue),
                                 UInt32(CH_OP_LOAD_INT.rawValue), UInt32(CH_OP_LOAD_CONST.rawValue),
                                 UInt32(CH_OP_LOAD_IMM.rawValue):
                                break
                            case UInt32(CH_OP_MOVE.rawValue):
                                if bIns.b == resReg { valid = false }
                            case UInt32(CH_OP_ADD.rawValue), UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                                if bIns.b == resReg || bIns.c == resReg { valid = false }
                            default:
                                valid = false
                            }
                            if !valid { break }
                            body.append(bIns)
                        }
                    }
                    if valid, let va = valAtom, !body.isEmpty {
                        labelPcs.insert(joinPc)
                        result[callIns.pc] = SunkCallSite(
                            startPc: callIns.pc,
                            calleeReg: calleeReg,
                            hasExplicitThis: isCallThis,
                            argc: argc,
                            resReg: resReg,
                            okAtomId: okAtomId,
                            valAtomId: va,
                            lazyArg: nil,
                            kind: .guardedMultiRead(bodyInsts: body, joinPc: joinPc)
                        )
                        i = joinIdx
                        continue
                    }
                }
            }

            i += 1
        }
        return result
    }

    private static func emitSunkCallSite(
        _ site: SunkCallSite,
        curFnId: Int,
        nregs: Int,
        scalarRegs: RegSet,
        liveIn: RegSet,
        prefix: String,
        inlineLeaves: [InlineLeafSpec],
        sunkLoops: [SunkObjLoopSpec],
        into out: inout String
    ) {
        let argBase = site.hasExplicitThis ? (site.calleeReg + 2) : (site.calleeReg + 1)
        let matchingLeaves = inlineLeaves.filter { leaf in
            guard leaf.supportsSunkFastPath && leaf.numParams == site.argc else { return false }
            if let lazy = site.lazyArg, leaf.sunkUsedParams.contains(lazy.paramIdx) { return false }
            return true
        }
        let matchingLoops = sunkLoops.filter { sl in
            guard sl.numParams == site.argc else { return false }
            if let lazy = site.lazyArg, sl.lazyStringParam != lazy.paramIdx { return false }
            return true
        }
        guard !matchingLeaves.isEmpty || !matchingLoops.isEmpty else { return }

        out += "    /* Sunk-result + lazy-arg callsite @pc \(site.startPc) */\n"
        out += "    do {\n"
        out += "        if (__builtin_expect(vm->hasFuelLimit || !ch_is_closure(r\(site.calleeReg)), 0)) break;\n"
        if let lazy = site.lazyArg {
            // Verify skipped string concat operands are inline strings (len <= 65536) so skipping concat is 100% side-effect-free!
            for r in lazy.checkRegs {
                out += "        if (__builtin_expect(!ch_is_string(r\(r)), 0)) break;\n"
                out += "        { uint32_t _so = ch_as_ptr(r\(r)); if (__builtin_expect(_so == 0, 0)) break;\n"
                out += "          ChCellHeader _sh; memcpy(&_sh, cage + _so, sizeof(_sh));\n"
                out += "          if (__builtin_expect(_sh.kind != CH_CELL_STRING_INLINE || _sh.extra > 65536u, 0)) break; }\n"
            }
        }
        out += "        uint32_t _sclOff = ch_as_ptr(r\(site.calleeReg));\n"
        out += "        ChCellHeader _sclHdr; memcpy(&_sclHdr, cage + _sclOff, sizeof(_sclHdr));\n"
        out += "        uint32_t _sbaseFn = _curFnId - \(curFnId)u;\n"
        out += "        uint32_t _slocalId = _sclHdr.extra - _sbaseFn;\n"
        let thisExpr = site.hasExplicitThis ? "r\(site.calleeReg + 1)" : "CH_ETAG_UNDEFINED"
        out += "        uint64_t _sv0 = CH_ETAG_FALSE, _sv1 = CH_ETAG_UNDEFINED;\n"
        out += "        int _sunkOk = 0;\n"
        var first = true
        for leaf in matchingLeaves {
            let kw = first ? "if" : "else if"
            first = false
            var argStr = "vm, cage, &vm->funcs[_sclHdr.extra], _sclOff, \(thisExpr)"
            for p in 0..<leaf.numParams where leaf.sunkUsedParams.contains(p) {
                argStr += ", r\(argBase + p)"
            }
            argStr += ", \(site.okAtomId)u, \(site.valAtomId)u, &_sv0, &_sv1"
            out += "        \(kw) (_slocalId == \(leaf.fnId)u) { _sunkOk = \(prefix)_inlsunk_\(leaf.fnId)(\(argStr)); }\n"
        }
        for sl in matchingLoops {
            let kw = first ? "if" : "else if"
            first = false
            out += "        \(kw) (_slocalId == \(sl.fnId)u) {\n"
            if let lp = sl.lazyStringParam, site.lazyArg == nil {
                // Verify lazy string param passed directly (e.g. "root") is an inline string (len <= 65536)
                out += "            if (__builtin_expect(ch_is_string(r\(argBase + lp)), 1)) {\n"
                out += "                uint32_t _lpo = ch_as_ptr(r\(argBase + lp));\n"
                out += "                if (__builtin_expect(_lpo != 0, 1)) {\n"
                out += "                    ChCellHeader _lph; memcpy(&_lph, cage + _lpo, sizeof(_lph));\n"
                out += "                    if (__builtin_expect(_lph.kind == CH_CELL_STRING_INLINE && _lph.extra <= 65536u, 1)) {\n"
                out += "                        _sunkOk = \(prefix)_sunkloop_\(sl.fnId)(vm, cage, _sbaseFn, _sclOff, r\(argBase), \(site.okAtomId)u, \(site.valAtomId)u, &_sv0, &_sv1, &_sunkPlanCache, 32);\n"
                out += "                    }\n"
                out += "                }\n"
                out += "            }\n"
            } else {
                out += "            _sunkOk = \(prefix)_sunkloop_\(sl.fnId)(vm, cage, _sbaseFn, _sclOff, r\(argBase), \(site.okAtomId)u, \(site.valAtomId)u, &_sv0, &_sv1, &_sunkPlanCache, 32);\n"
            }
            out += "        }\n"
        }
        out += "        if (__builtin_expect(_sunkOk && _sv0 == CH_ETAG_TRUE, 1)) {\n"
        switch site.kind {
        case .negatedSingleRead(let valDst, let afterPc):
            out += "            r\(valDst) = _sv1;\n"
            out += "            goto L_pc_\(afterPc);\n"
        case .guardedMultiRead(let bodyInsts, let joinPc):
            // Store unwrapped payload directly in resReg so any slow-path spill/reload roots it cleanly!
            out += "            r\(site.resReg) = _sv1;\n"
            // The registers that are live before the call, and those that this code has written.
            var valid = liveIn
            valid.insert(site.resReg)
            for bIns in bodyInsts {
                let ba = bIns.a, bb = bIns.b, bc = bIns.c
                defer {
                    valid.insert(ba)
                    if bIns.op == UInt32(CH_OP_INC_REG.rawValue) || bIns.op == UInt32(CH_OP_DEC_REG.rawValue), bc == Int(CH_UPDATE_KEEP_OLD) {
                        valid.insert(bb)
                    }
                }
                switch bIns.op {
                case UInt32(CH_OP_GET_PROP.rawValue):
                    if bb == site.resReg {
                        out += "            r\(ba) = r\(site.resReg);\n"
                    } else {
                        out += "            { uint64_t _out = CH_ETAG_UNDEFINED; uint32_t _accFn = 0;\n"
                        out += "              int _hit = ch_aot_get_prop(vm, cage, vm->picEpoch, r\(bb), &ics[\(bIns.extIC)], &_out, &_accFn);\n"
                        out += "              if (__builtin_expect(_hit != 1, 0)) {\n"
                        out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                  ")
                        out += "                  int32_t _st = ch_aot_get_prop_slow(vm, fp, _hit, r\(bb), \(bIns.extAtom)u, &ics[\(bIns.extIC)], _accFn, &_out);\n"
                        out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                  ")
                        out += checkStatusCode("_st", indent: "                  ")
                        out += "              }\n"
                        out += "              r\(ba) = _out; }\n"
                    }
                case UInt32(CH_OP_INC_REG.rawValue):
                    out += "            if (__builtin_expect(ch_is_number(r\(ba)), 1)) { r\(ba) = ch_f64_to_u64_nonan(ch_u64_to_f64(r\(ba)) + 1.0); }\n"
                    out += "            else {\n"
                    if bIns.c == Int(CH_UPDATE_KEEP_OLD) {
                        out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                        out += "                uint64_t _old = CH_ETAG_UNDEFINED;\n"
                        out += "                int32_t _stOld = ch_slow_to_numeric(vm, r\(ba), &_old);\n"
                        out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                        out += checkStatusCode("_stOld", indent: "                ")
                        out += "                r\(bIns.b) = r\(ba) = _old;\n"
                    }
                    out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                    out += "                uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "                int32_t _st = ch_slow_binary_op(vm, CH_OP_INC_REG, r\(ba), CH_ETAG_UNDEFINED, &_out);\n"
                    out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                    out += checkStatusCode("_st", indent: "                ")
                    out += "                r\(ba) = _out;\n"
                    out += "            }\n"
                case UInt32(CH_OP_DEC_REG.rawValue):
                    out += "            if (__builtin_expect(ch_is_number(r\(ba)), 1)) { r\(ba) = ch_f64_to_u64_nonan(ch_u64_to_f64(r\(ba)) - 1.0); }\n"
                    out += "            else {\n"
                    if bIns.c == Int(CH_UPDATE_KEEP_OLD) {
                        out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                        out += "                uint64_t _old = CH_ETAG_UNDEFINED;\n"
                        out += "                int32_t _stOld = ch_slow_to_numeric(vm, r\(ba), &_old);\n"
                        out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                        out += checkStatusCode("_stOld", indent: "                ")
                        out += "                r\(bIns.b) = r\(ba) = _old;\n"
                    }
                    out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                    out += "                uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "                int32_t _st = ch_slow_binary_op(vm, CH_OP_DEC_REG, r\(ba), CH_ETAG_UNDEFINED, &_out);\n"
                    out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                    out += checkStatusCode("_st", indent: "                ")
                    out += "                r\(ba) = _out;\n"
                    out += "            }\n"
                case UInt32(CH_OP_ADD.rawValue):
                    out += "            if (__builtin_expect(ch_is_number(r\(bb)) && ch_is_number(r\(bc)), 1)) { r\(ba) = ch_f64_to_u64(ch_u64_to_f64(r\(bb)) + ch_u64_to_f64(r\(bc))); }\n"
                    out += "            else {\n"
                    out += "                uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "                if (__builtin_expect(!ch_concat_str_fast(vm, r\(bb), r\(bc), &_out), 0)) {\n"
                    out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                    ")
                    out += "                    int32_t _st = ch_slow_add(vm, r\(bb), r\(bc), &_out);\n"
                    out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                    ")
                    out += checkStatusCode("_st", indent: "                    ")
                    out += "                }\n"
                    out += "                r\(ba) = _out;\n"
                    out += "            }\n"
                case UInt32(CH_OP_SUB.rawValue), UInt32(CH_OP_MUL.rawValue):
                    let opStr = bIns.op == UInt32(CH_OP_SUB.rawValue) ? "-" : "*"
                    out += "            if (__builtin_expect(ch_is_number(r\(bb)) && ch_is_number(r\(bc)), 1)) { r\(ba) = ch_f64_to_u64(ch_u64_to_f64(r\(bb)) \(opStr) ch_u64_to_f64(r\(bc))); }\n"
                    out += "            else {\n"
                    out += spillCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                    out += "                uint64_t _out = CH_ETAG_UNDEFINED;\n"
                    out += "                int32_t _st = ch_slow_binary_op(vm, \(bIns.op)u, r\(bb), r\(bc), &_out);\n"
                    out += reloadCode(mask: valid, scalarRegs: scalarRegs, indent: "                ")
                    out += checkStatusCode("_st", indent: "                ")
                    out += "                r\(ba) = _out;\n"
                    out += "            }\n"
                case UInt32(CH_OP_MOVE.rawValue):
                    if ba != bb { out += "            r\(ba) = r\(bb);\n" }
                case UInt32(CH_OP_LOAD_INT.rawValue):
                    out += "            r\(ba) = ch_f64_to_u64_nonan((double)\(bIns.sbx));\n"
                case UInt32(CH_OP_LOAD_CONST.rawValue):
                    out += "            r\(ba) = ch_f64_to_u64(consts[\(bIns.bx)]);\n"
                case UInt32(CH_OP_LOAD_IMM.rawValue):
                    let tag = bb == 1 ? "CH_ETAG_NULL" : (bb == 2 ? "CH_ETAG_FALSE" : (bb == 3 ? "CH_ETAG_TRUE" : (bb == 4 ? "CH_ETAG_EMPTY" : "CH_ETAG_UNDEFINED")))
                    out += "            r\(ba) = \(tag);\n"
                default:
                    break
                }
            }
            out += "            goto L_pc_\(joinPc);\n"
        }
        out += "        }\n"
        out += "    } while (0);\n"
    }
}
