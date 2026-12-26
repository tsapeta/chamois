import CChamoisABI
import ChamoisCore
import Foundation

/// Immutable, reusable in-memory snapshot of a quiescent `JSVM`.
///
/// Captures the major-GC-compacted 32-bit offset heap cage (via OS Copy-on-Write remap on macOS
/// for large heaps or `memcpy`), `AtomTable`, `ShapeTable`, loaded bytecode/AOT modules, realms,
/// ES6 collections, plain `ArrayBuffer`s, symbol registries, and native bindings.
///
/// A single `VMCheckpoint` can be used to:
/// - Atomically rewind the owning VM with `try vm.rollback(to: checkpoint)` (as many times as needed).
/// - Spawn independent isolated VMs in microseconds with `try checkpoint.fork()` or `try vm.fork()`.
// @ref LLP 0006#in-memory-checkpoints-rollback-and-fork -- Microsecond CoW checkpoints, rollback, and isolated forks over 32-bit cage offsets
public final class VMCheckpoint: @unchecked Sendable {
    let sourceVmId: UInt32
    let sourceConfiguration: JSVMConfiguration
    let regCapacity: Int
    let frameCapacity: Int
    let hasJsiState: Bool

    let heapSnapshot: HeapSnapshotImage
    let atomSnapshot: AtomTable.Snapshot
    let shapeSnapshot: ShapeTable.Snapshot

    // Cloned loaded modules & function metadata rebased onto this checkpoint's cloned modules.
    let modules: [LoadedModule]
    let mappedModuleIndices: [Int]
    let funcMetas: [ChFuncMeta]
    let funcOrigins: [ChFuncOrigin]
    let mappedSlotCount: Int
    let mappedFuncSlots: [UInt32]
    let cachedFuncNameIds: [Int]

    // Primary mapped .chbc v2 C fast-materialization metadata (strPool & atomMap re-derived from modules[mappedModIndex]).
    let hasPrimaryMappedModule: Bool
    let mappedModIndex: UInt32
    let mappedBaseFnId: UInt32
    let mappedFuncCount: UInt32
    let mappedRealmPad: UInt32
    let mappedTotalCodeWords: UInt32
    let mappedTotalConsts: UInt32
    let mappedStringCount: UInt32
    let mappedAtomCount: UInt32
    let mappedUtf8BlobSize: UInt32
    let mappedFuncTable: UnsafePointer<UInt8>?
    let mappedCodeSection: UnsafePointer<UInt32>?
    let mappedConstSection: UnsafePointer<Double>?
    let mappedStringTable: UnsafePointer<UInt8>?
    let mappedUtf8Blob: UnsafePointer<UInt8>?
    let mappedFuncOverflow: UnsafePointer<UInt8>?
    let mappedFuncOverflowCount: UInt32

    // Realms & active realm snapshot
    let activeRealm: JSRealmState
    let realms: [JSRealmState]

    // VM-wide roots, registries, and shape metadata
    let templateSites: [UInt64: JSValue]
    let nextPrivateKeyId: UInt64
    let argumentsShapes: [UInt64: UInt32]
    let mappedArgTransitions: [UInt64: (shape: UInt32, slot: UInt32)]
    let mappedArgAtoms: [UInt32]
    let assignShapeCounts: [UInt32: UInt32]
    let regExpShapeId: UInt32
    let regExpFlagsStrings: [UInt8: JSValue]
    let reSourceAtomId: UInt32
    let reFlagsAtomId: UInt32
    let lastIndexAtomId: UInt32
    let dateShapeId: UInt32
    let defaultPromiseCtor: JSValue
    let promiseShapeId: UInt32
    let promiseRecShapeId: UInt32
    let pristinePromiseProtoShape: UInt32
    let pristinePromiseProtoCtorSlot: UInt32
    let jsonSawBoxedPrimitive: Bool

    let nextSymbolId: UInt32
    let globalSymbolRegistry: [String: JSValue]
    let wellKnownSymbols: [String: JSValue]
    let oldSymbolByAtomId: [UInt32: JSValue]

    let microtaskQueue: ContiguousArray<MicrotaskJob>
    let keptAliveValues: [JSValue]
    let pendingFinalizerJobs: [(callback: JSValue, heldValue: JSValue)]
    let hasEventLoop: Bool

    // Collections
    let mapBackings: [UInt32: JSMapBacking]
    let setBackings: [UInt32: JSSetBacking]
    let weakMapBackings: [UInt32: JSWeakMapBacking]
    let weakSetBackings: [UInt32: JSWeakSetBacking]
    let weakRefBackings: [UInt32: JSWeakRefBacking]
    let lazyErrorStacks: [UInt32: JSVM.LazyErrorStack]
    let nextLazyErrorStackId: UInt32
    let finalizationRegistryBackings: [UInt32: JSFinalizationRegistryBacking]
    let arrayExpandos: [UInt32: JSValue]
    let nextCollectionId: UInt32
    let collectionIdAtomCached: UInt32
    let collectionShape: UInt32
    let dataPropDescShape: UInt32
    let accessorPropDescShape: UInt32

    // RegExp pristine fast-path metadata
    let pristineRegExpProtoShape: UInt32
    let pristineRegExpProtoExecSlot: UInt32
    let defaultRegExpExecNativeId: UInt32
    let pristineRegExpProtoReplaceSlot: UInt32
    let defaultRegExpReplaceNativeId: UInt32
    let pristineRegExpProtoSplitSlot: UInt32
    let defaultRegExpSplitNativeId: UInt32
    let pristineRegExpProtoMatchSlot: UInt32
    let defaultRegExpMatchNativeId: UInt32
    let pristineRegExpProtoCtorSlot: UInt32
    let pristineRegExpCtorShape: UInt32
    let regExpResultExpandoShapeId: UInt32
    let regExpProtoAccessorsMutated: Bool

    let symPrimAtom: UInt32
    let lazyPropsAtom: UInt32
    let lazyPropertyTables: [LazyPropertyTable?]
    let freeLazyPropertyIds: [UInt32]
    let activeLazyTableCount: Int
    let activeRealmTypedArraysGroup: LazyPropertyGroup?
    let externalMemoryPressureBytes: Int
    let oldIntrinsicRoots: [JSValue]
    let moduleImportMetas: [String: JSValue]
    let moduleNamespaceCache: [String: JSValue]
    let intlBackings: [UInt32: JSIntlBacking]
    let nextIntlBackingId: UInt32

    // Host roots (restored on same-VM rollback; omitted on fork)
    let hostRootSlots: ContiguousArray<HostRootSlot>
    let freeHostRootSlots: ContiguousArray<UInt32>
    let activeHostRootCount: Int

    // Swift host objects & class metadata
    let hostObjects: [AnyObject?]
    let freeHostIds: [UInt32]
    let liveHostCount: Int
    let hostIdentityMap: [ObjectIdentifier: HeapPtr32]
    let fastGetters: [ChFastGetterFn?]
    let fastSetters: [ChFastSetterFn?]
    let swiftClasses: [ObjectIdentifier: JSVM.RegisteredSwiftClass]
    let derivedHostShapes: [UInt64: UInt32]

    // Native functions & bound function metadata
    let dynamicCodeCompiler: DynamicCodeCompiler?
    let nativeFunctions: [NativeFunction]
    let nativeFnMeta: [(name: String, length: Int)]
    let nativeConstructors: [UInt32: NativeFunction]
    let nativeFnCustomProto: [UInt32: JSValue]
    let nativeFnRealm: [UInt32: UInt32]
    let nativeCtorProtoKind: [UInt32: RealmProtoKind]
    let accessorJSValues: [UInt32: JSValue]
    let boundFnCallId: UInt32
    let boundFnCtorId: UInt32
    let boundFnShape: UInt32
    let builtinNativeCount: Int
    let webGlobalsInstalled: Bool
    let nativeFnSnapshotKeys: [UInt32: String]
    let modNsTrapsBaseIdx: Int

    // Host hooks
    let canBlock: Bool
    let dynamicImportHandler: ((JSVM, String, String, JSValue, String) throws -> JSValue)?
    let evalSourceHandler: ((JSVM, String) throws -> JSValue)?
    let onRealmCreated: ((JSVM) throws -> Void)?

    // ChVmState scalars & canonical old-gen strings
    let typeofUndefined: UInt64
    let typeofBoolean: UInt64
    let typeofNumber: UInt64
    let typeofString: UInt64
    let typeofObject: UInt64
    let typeofFunction: UInt64
    let typeofSymbol: UInt64
    let typeofBigInt: UInt64
    let doneStr: UInt64
    let asciiCharStrings: [UInt64]
    let arrayPushNativeId: UInt32
    let pristineArrayProtoShape: UInt32
    let pristineObjectProtoShape: UInt32
    let safeArrayProtoShape: UInt32
    let safeObjectProtoShape: UInt32
    let arrayIterShape: UInt32
    let iterResultShape: UInt32
    let pristineArrayProtoIterSlot: UInt32
    let pristineArrayIterProtoShape: UInt32
    let pristineIteratorProtoShape: UInt32
    let pristineArrayIterProtoNextSlot: UInt32
    let arrayCtorNativeId: UInt32
    let pristineArrayProtoCtorSlot: UInt32
    let pristineArrayCtorPropsShape: UInt32
    let pristineArrayCtorSpeciesSlot: UInt32
    let arraySpeciesGetterId: UInt32
    let hasInstanceDefined: UInt32
    let collShape: UInt32
    let genShapeId: UInt32
    let hasUserNativeProto: UInt32
    let argsShapes: [UInt32]
    let hasFuelLimit: UInt32
    let fuelBudgetLeft: Int64
    let fuelSpent: UInt64

    /// Size of the compacted old-gen heap captured in this checkpoint (bytes).
    public var heapUsedBytes: Int { heapSnapshot.oldUsedBytes }

    init(from vm: JSVM, heapSnapshot: HeapSnapshotImage) throws {
        self.sourceVmId = vm.vmId
        self.sourceConfiguration = vm.configuration
        self.regCapacity = vm.regCapacity
        self.frameCapacity = vm.frameCapacity
        self.hasJsiState = vm.jsiHostObjects.contains(where: { $0 != nil })
            || vm.nativeStates.contains(where: { $0 != nil })
            || vm.jsiHostFunctions.contains(where: { $0 != nil })

        self.heapSnapshot = heapSnapshot
        self.atomSnapshot = vm.atomTable.captureSnapshot()
        self.shapeSnapshot = vm.shapes.captureSnapshot()

        // Clone every loaded module and rebase ChFuncMeta pointers onto the cloned modules.
        var clonedModules: [LoadedModule] = []
        var cloneResults: [LoadedModule.CloneResult] = []
        clonedModules.reserveCapacity(vm.loadedModules.count)
        cloneResults.reserveCapacity(vm.loadedModules.count)
        for mod in vm.loadedModules {
            let res = try mod.cloneForSnapshot()
            clonedModules.append(res.module)
            cloneResults.append(res)
        }
        self.modules = clonedModules

        var mappedIdxList: [Int] = []
        mappedIdxList.reserveCapacity(vm.mappedModules.count)
        for m in vm.mappedModules {
            mappedIdxList.append(Int(m.moduleIndex))
        }
        self.mappedModuleIndices = mappedIdxList

        let fCount = vm.funcCount
        var metas: [ChFuncMeta] = []
        var origins: [ChFuncOrigin] = []
        metas.reserveCapacity(fCount)
        origins.reserveCapacity(fCount)
        for i in 0..<fCount {
            let orig = vm.funcOriginsPtr[i]
            origins.append(orig)
            var fm = vm.funcMetaPtr[i]
            // @ref LLP 0004#opt-in-arm64-runtime-jit -- Strip VM-private JIT code pointers before capturing an immutable checkpoint
            if (fm.pad0 & UInt8(CH_FUNC_FLAG_JIT)) != 0 {
                fm.aotFn = nil
                fm.pad0 &= ~UInt8(CH_FUNC_FLAG_JIT)
            }
            let modIdx = Int(orig.modIndex)
            if modIdx < cloneResults.count {
                let cr = cloneResults[modIdx]
                fm.code = cr.rebaseCode(fm.code)
                fm.consts = cr.rebaseConsts(fm.consts)
                fm.ics = cr.rebaseICs(fm.ics)
                fm.strPool = UnsafePointer(cr.module.strPoolBuf)
                fm.atomMap = UnsafePointer(cr.module.atomMapBuf)
                fm.litBuf = cr.module.litBufPtr.map { UnsafePointer($0) }
            }
            metas.append(fm)
        }
        self.funcMetas = metas
        self.funcOrigins = origins

        self.mappedSlotCount = vm.mappedSlotCount
        if vm.mappedSlotCount > 0, let slots = vm.mappedFuncSlotsPtr {
            self.mappedFuncSlots = Array(UnsafeBufferPointer(start: slots, count: vm.mappedSlotCount))
        } else {
            self.mappedFuncSlots = []
        }
        self.cachedFuncNameIds = vm.cachedFuncNameIds

        let st = vm.statePtr.pointee
        self.hasPrimaryMappedModule = st.mappedFuncTable != nil
        self.mappedModIndex = st.mappedModIndex
        self.mappedBaseFnId = st.mappedBaseFnId
        self.mappedFuncCount = st.mappedFuncCount
        self.mappedRealmPad = st.mappedRealmPad
        self.mappedTotalCodeWords = st.mappedTotalCodeWords
        self.mappedTotalConsts = st.mappedTotalConsts
        self.mappedStringCount = st.mappedStringCount
        self.mappedAtomCount = st.mappedAtomCount
        self.mappedUtf8BlobSize = st.mappedUtf8BlobSize
        self.mappedFuncTable = st.mappedFuncTable
        self.mappedCodeSection = st.mappedCodeSection
        self.mappedConstSection = st.mappedConstSection
        self.mappedStringTable = st.mappedStringTable
        self.mappedUtf8Blob = st.mappedUtf8Blob
        self.mappedFuncOverflow = st.mappedFuncOverflow
        self.mappedFuncOverflowCount = st.mappedFuncOverflowCount

        // Realms & active realm are cloned alongside lazyPropertyTables below so
        // shared LazyPropertyGroup instances stay 1:1 with cloned tables.

        self.templateSites = vm.templateSites
        self.nextPrivateKeyId = vm.nextPrivateKeyId
        self.argumentsShapes = vm.argumentsShapes
        self.mappedArgTransitions = vm.mappedArgTransitions
        self.mappedArgAtoms = vm.mappedArgAtoms
        self.assignShapeCounts = vm.assignShapeCounts
        self.regExpShapeId = vm.regExpShapeId
        self.regExpFlagsStrings = vm.regExpFlagsStrings
        self.reSourceAtomId = vm.reSourceAtomId
        self.reFlagsAtomId = vm.reFlagsAtomId
        self.lastIndexAtomId = vm.lastIndexAtomId
        self.dateShapeId = vm.dateShapeId
        self.defaultPromiseCtor = vm.defaultPromiseCtor
        self.promiseShapeId = vm.promiseShapeId
        self.promiseRecShapeId = vm.promiseRecShapeId
        self.pristinePromiseProtoShape = vm.pristinePromiseProtoShape
        self.pristinePromiseProtoCtorSlot = vm.pristinePromiseProtoCtorSlot
        self.jsonSawBoxedPrimitive = vm.jsonSawBoxedPrimitive

        self.nextSymbolId = vm.nextSymbolId
        self.globalSymbolRegistry = vm.globalSymbolRegistry
        self.wellKnownSymbols = vm.wellKnownSymbols
        self.oldSymbolByAtomId = vm.oldSymbolByAtomId

        let mHead = Int(st.microtaskHead)
        let mTail = Int(st.microtaskTail)
        if let mBuf = st.microtasks, mHead < mTail {
            var q: ContiguousArray<MicrotaskJob> = []
            q.reserveCapacity(mTail - mHead)
            for i in mHead..<mTail {
                q.append(MicrotaskJob(
                    callback: JSValue(raw: mBuf[i].callback),
                    arg0: JSValue(raw: mBuf[i].arg0),
                    swallowJSException: mBuf[i].swallowJSException != 0,
                    flags: mBuf[i].pad
                ))
            }
            self.microtaskQueue = q
        } else {
            self.microtaskQueue = []
        }
        self.keptAliveValues = vm.keptAliveValues
        self.pendingFinalizerJobs = vm.pendingFinalizerJobs
        self.hasEventLoop = vm._eventLoop != nil

        var mapsCopy: [UInt32: JSMapBacking] = [:]
        mapsCopy.reserveCapacity(vm.mapBackings.count)
        for (id, b) in vm.mapBackings { mapsCopy[id] = b.clone() }
        self.mapBackings = mapsCopy

        var setsCopy: [UInt32: JSSetBacking] = [:]
        setsCopy.reserveCapacity(vm.setBackings.count)
        for (id, b) in vm.setBackings { setsCopy[id] = b.clone() }
        self.setBackings = setsCopy

        var weakMapsCopy: [UInt32: JSWeakMapBacking] = [:]
        weakMapsCopy.reserveCapacity(vm.weakMapBackings.count)
        for (id, b) in vm.weakMapBackings { weakMapsCopy[id] = b.clone() }
        self.weakMapBackings = weakMapsCopy
        var weakSetsCopy: [UInt32: JSWeakSetBacking] = [:]
        weakSetsCopy.reserveCapacity(vm.weakSetBackings.count)
        for (id, b) in vm.weakSetBackings { weakSetsCopy[id] = b.clone() }
        self.weakSetBackings = weakSetsCopy
        self.weakRefBackings = vm.weakRefBackings
        self.lazyErrorStacks = vm.lazyErrorStacks
        self.nextLazyErrorStackId = vm.nextLazyErrorStackId
        self.finalizationRegistryBackings = vm.finalizationRegistryBackings
        self.arrayExpandos = vm.arrayExpandos
        self.nextCollectionId = vm.nextCollectionId
        self.collectionIdAtomCached = vm.collectionIdAtomCached
        self.collectionShape = vm.collectionShape
        self.dataPropDescShape = vm.dataPropDescShape
        self.accessorPropDescShape = vm.accessorPropDescShape

        self.pristineRegExpProtoShape = vm.pristineRegExpProtoShape
        self.pristineRegExpProtoExecSlot = vm.pristineRegExpProtoExecSlot
        self.defaultRegExpExecNativeId = vm.defaultRegExpExecNativeId
        self.pristineRegExpProtoReplaceSlot = vm.pristineRegExpProtoReplaceSlot
        self.defaultRegExpReplaceNativeId = vm.defaultRegExpReplaceNativeId
        self.pristineRegExpProtoSplitSlot = vm.pristineRegExpProtoSplitSlot
        self.defaultRegExpSplitNativeId = vm.defaultRegExpSplitNativeId
        self.pristineRegExpProtoMatchSlot = vm.pristineRegExpProtoMatchSlot
        self.defaultRegExpMatchNativeId = vm.defaultRegExpMatchNativeId
        self.pristineRegExpProtoCtorSlot = vm.pristineRegExpProtoCtorSlot
        self.pristineRegExpCtorShape = vm.pristineRegExpCtorShape
        self.regExpResultExpandoShapeId = vm.regExpResultExpandoShapeId
        self.regExpProtoAccessorsMutated = vm.regExpProtoAccessorsMutated

        self.symPrimAtom = vm.symPrimAtom
        self.lazyPropsAtom = vm.lazyPropsAtom
        var cpGroupMap: [ObjectIdentifier: LazyPropertyGroup] = [:]
        func cloneGroupForCheckpoint(_ g: LazyPropertyGroup?) -> LazyPropertyGroup? {
            guard let g else { return nil }
            let gid = ObjectIdentifier(g)
            if let existing = cpGroupMap[gid] { return existing }
            let c = g.clone()
            cpGroupMap[gid] = c
            return c
        }
        self.lazyPropertyTables = vm.lazyPropertyTables.map {
            $0?.clone(groupMap: &cpGroupMap, includeReleaseHooks: false)
        }
        self.freeLazyPropertyIds = vm.freeLazyPropertyIds
        self.activeLazyTableCount = vm.activeLazyTableCount
        self.activeRealmTypedArraysGroup = cloneGroupForCheckpoint(vm.activeRealmTypedArraysGroup)

        var activeRealmCopy = vm.captureActiveRealmState()
        activeRealmCopy.typedArraysLazyGroup = cloneGroupForCheckpoint(activeRealmCopy.typedArraysLazyGroup)
        self.activeRealm = activeRealmCopy
        self.realms = vm.realms.map { r in
            var copy = r
            copy.typedArraysLazyGroup = cloneGroupForCheckpoint(r.typedArraysLazyGroup)
            return copy
        }
        self.externalMemoryPressureBytes = vm.externalMemoryPressureBytes
        self.oldIntrinsicRoots = vm.oldIntrinsicRoots
        self.moduleImportMetas = vm.moduleImportMetas
        self.moduleNamespaceCache = vm.moduleNamespaceCache
        self.intlBackings = vm.intlBackings
        self.nextIntlBackingId = vm.nextIntlBackingId

        self.hostRootSlots = vm.hostRootSlots
        self.freeHostRootSlots = vm.freeHostRootSlots
        self.activeHostRootCount = vm.activeHostRootCount

        self.hostObjects = vm.hostObjects
        self.freeHostIds = vm.freeHostIds
        self.liveHostCount = vm.liveHostCount
        self.hostIdentityMap = vm.hostIdentityMap
        self.fastGetters = vm.fastGetterCount > 0
            ? Array(UnsafeBufferPointer(start: vm.fastGetterBuf, count: vm.fastGetterCount))
            : []
        self.fastSetters = vm.fastSetterCount > 0
            ? Array(UnsafeBufferPointer(start: vm.fastSetterBuf, count: vm.fastSetterCount))
            : []
        self.swiftClasses = vm.swiftClasses
        self.derivedHostShapes = vm.derivedHostShapes

        self.dynamicCodeCompiler = vm.dynamicCodeCompiler
        self.nativeFunctions = vm.nativeFunctions
        self.nativeFnMeta = vm.nativeFnMeta
        self.nativeConstructors = vm.nativeConstructors
        self.nativeFnCustomProto = vm.nativeFnCustomProto
        self.nativeFnRealm = vm.nativeFnRealm
        self.nativeCtorProtoKind = vm.nativeCtorProtoKind
        self.accessorJSValues = vm.accessorJSValues
        self.boundFnCallId = vm.boundFnCallId
        self.boundFnCtorId = vm.boundFnCtorId
        self.boundFnShape = vm.boundFnShape
        self.builtinNativeCount = vm.builtinNativeCount
        self.webGlobalsInstalled = vm.webGlobalsInstalled
        self.nativeFnSnapshotKeys = vm.nativeFnSnapshotKeys
        self.modNsTrapsBaseIdx = vm.modNsTrapsBaseIdx

        self.canBlock = vm.canBlock
        self.dynamicImportHandler = vm.dynamicImportHandler
        self.evalSourceHandler = vm.evalSourceHandler
        self.onRealmCreated = vm.onRealmCreated

        self.typeofUndefined = st.typeofUndefined
        self.typeofBoolean = st.typeofBoolean
        self.typeofNumber = st.typeofNumber
        self.typeofString = st.typeofString
        self.typeofObject = st.typeofObject
        self.typeofFunction = st.typeofFunction
        self.typeofSymbol = st.typeofSymbol
        self.typeofBigInt = st.typeofBigInt
        self.doneStr = st.doneStr
        self.asciiCharStrings = Array(UnsafeBufferPointer(start: vm.asciiCharStringsBuf, count: 128))
        self.arrayPushNativeId = st.arrayPushNativeId
        self.pristineArrayProtoShape = st.pristineArrayProtoShape
        self.pristineObjectProtoShape = st.pristineObjectProtoShape
        self.safeArrayProtoShape = st.safeArrayProtoShape
        self.safeObjectProtoShape = st.safeObjectProtoShape
        self.arrayIterShape = st.arrayIterShape
        self.iterResultShape = st.iterResultShape
        self.pristineArrayProtoIterSlot = st.pristineArrayProtoIterSlot
        self.pristineArrayIterProtoShape = st.pristineArrayIterProtoShape
        self.pristineIteratorProtoShape = st.pristineIteratorProtoShape
        self.pristineArrayIterProtoNextSlot = st.pristineArrayIterProtoNextSlot
        self.arrayCtorNativeId = st.arrayCtorNativeId
        self.pristineArrayProtoCtorSlot = st.pristineArrayProtoCtorSlot
        self.pristineArrayCtorPropsShape = st.pristineArrayCtorPropsShape
        self.pristineArrayCtorSpeciesSlot = st.pristineArrayCtorSpeciesSlot
        self.arraySpeciesGetterId = st.arraySpeciesGetterId
        self.hasInstanceDefined = st.hasInstanceDefined
        self.collShape = st.collShape
        self.genShapeId = st.genShapeId
        self.hasUserNativeProto = st.hasUserNativeProto

        let argsShapeCount = 2 * (Int(CH_ARGS_FAST_MAX) + 1)
        var capturedArgsShapes = [UInt32](repeating: 0, count: argsShapeCount)
        withUnsafePointer(to: st.argsShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UInt32.self, capacity: argsShapeCount) { ptr in
                for i in 0..<argsShapeCount {
                    capturedArgsShapes[i] = ptr[i]
                }
            }
        }
        self.argsShapes = capturedArgsShapes
        self.hasFuelLimit = st.hasFuelLimit
        self.fuelBudgetLeft = st.fuelBudgetLeft
        self.fuelSpent = st.fuelSpent
    }

    /// Creates a brand-new independent `JSVM` initialized from this checkpoint in microseconds.
    ///
    /// The forked VM starts with an isolated heap cage, isolated collections, isolated `ArrayBuffer`
    /// memory, and unlimited fuel. It skips builtin installation completely.
    public func fork(configuration: JSVMConfiguration? = nil) throws -> JSVM {
        if hasJsiState {
            throw VMError.runtimeError("Cannot fork a VM checkpoint that contains live JSI host objects, host functions, or native states")
        }
        let cfg = configuration ?? sourceConfiguration
        let mintedId = allocateNextVMId()
        let freshHeap = HeapCage(matchingLayoutOf: heapSnapshot)
        let child = JSVM(
            vmId: mintedId,
            heap: freshHeap,
            regStackCapacity: regCapacity,
            frameStackCapacity: frameCapacity,
            configuration: cfg,
            bootstrapBuiltins: false
        )
        try child.applyCheckpoint(self, isFork: true)
        return child
    }
}

extension JSVM {
    /// Captures an immutable, reusable in-memory checkpoint of this VM at a quiescent boundary.
    ///
    /// Runs one major GC to compact all live heap cells into old-gen, then captures the compacted
    /// heap image and VM side-tables. Use `rollback(to:)` to rewind this VM atomically or
    /// `checkpoint.fork()` / `vm.fork()` to spawn isolated sandboxes in microseconds.
    public func checkpoint(drainMicrotasks shouldDrainMicrotasks: Bool = true) throws -> VMCheckpoint {
        let token = VMLockToken(vm: self)
        defer { token.keepAlive() }
        syncFromC()

        guard statePtr.pointee.fp == nil else {
            throw VMError.runtimeError("Cannot checkpoint JSVM while JS call frames are active")
        }
        guard tempRoots.count == 0,
              statePtr.pointee.cTempRootCount == 0,
              statePtr.pointee.cRootChain == nil,
              activeRecordRoot == nil else {
            throw VMError.runtimeError("Cannot checkpoint JSVM while temporary GC roots are active")
        }

        if shouldDrainMicrotasks && statePtr.pointee.microtaskHead < statePtr.pointee.microtaskTail {
            try drainMicrotasks()
        }

        try collectMajorGC()
        let heapSnap = try heap.captureCompactedOldGenSnapshot()
        return try VMCheckpoint(from: self, heapSnapshot: heapSnap)
    }

    /// Atomically rewinds this VM back to `checkpoint`, undoing all heap, global, shape,
    /// `Map`/`Set`, and `ArrayBuffer` mutations performed since the checkpoint was captured.
    ///
    /// Clears any pending JS exception and restores the fuel limit that was active at checkpoint time,
    /// making it safe to recover after untrusted code throws or runs out of fuel.
    public func rollback(to checkpoint: VMCheckpoint) throws {
        let token = VMLockToken(vm: self)
        defer { token.keepAlive() }
        syncFromC()

        guard checkpoint.sourceVmId == vmId else {
            throw VMError.runtimeError("VMCheckpoint belongs to VM #\(checkpoint.sourceVmId), not VM #\(vmId); use checkpoint.fork() to spawn a new VM")
        }
        guard statePtr.pointee.fp == nil else {
            throw VMError.runtimeError("Cannot rollback JSVM while JS call frames are active")
        }
        guard tempRoots.count == 0,
              statePtr.pointee.cTempRootCount == 0,
              statePtr.pointee.cRootChain == nil,
              activeRecordRoot == nil else {
            throw VMError.runtimeError("Cannot rollback JSVM while temporary GC roots are active")
        }

        try applyCheckpoint(checkpoint, isFork: false)
    }

    /// Forks a new independent `JSVM` from this VM's current quiescent state.
    public func fork(
        drainMicrotasks: Bool = true,
        configuration: JSVMConfiguration? = nil
    ) throws -> JSVM {
        let cp = try checkpoint(drainMicrotasks: drainMicrotasks)
        return try cp.fork(configuration: configuration)
    }

    func applyCheckpoint(_ cp: VMCheckpoint, isFork: Bool) throws {
        // 1. Clear all ephemeral C & Swift caches BEFORE dropping post-checkpoint collections or shapes.
        resetEphemeralCachesForSnapshot()

        // 2. Restore compacted old-gen cage image & external ArrayBuffers.
        try heap.restoreCompactedOldGenSnapshot(cp.heapSnapshot)

        // 3. Restore AtomTable & ShapeTable (keeping watchedAtomFlag pointing to this VM's ChVmState).
        atomTable.restore(from: cp.atomSnapshot)
        shapes.restore(from: cp.shapeSnapshot)
        shapes.watchedAtomFlag = (UnsafeMutableRawPointer(statePtr) + MemoryLayout<ChVmState>.offset(of: \ChVmState.hasInstanceDefined)!)
            .assumingMemoryBound(to: UInt32.self)

        // 4. Clone checkpoint modules into this VM and rebase ChFuncMeta pointers.
        var restoredModules: [LoadedModule] = []
        var cloneResults: [LoadedModule.CloneResult] = []
        restoredModules.reserveCapacity(cp.modules.count)
        cloneResults.reserveCapacity(cp.modules.count)
        for mod in cp.modules {
            let res = try mod.cloneForSnapshot()
            restoredModules.append(res.module)
            cloneResults.append(res)
        }
        loadedModules = restoredModules
        mappedModules = cp.mappedModuleIndices.compactMap { idx in
            idx < restoredModules.count ? restoredModules[idx] : nil
        }
        lastMappedModuleCache = nil

        let fCount = cp.funcMetas.count
        if fCount > funcMetaCap {
            ensureFuncMetaCapacity(fCount)
        }
        for i in 0..<fCount {
            let orig = cp.funcOrigins[i]
            funcOriginsPtr[i] = orig
            var fm = cp.funcMetas[i]
            let modIdx = Int(orig.modIndex)
            if modIdx < cloneResults.count {
                let cr = cloneResults[modIdx]
                fm.code = cr.rebaseCode(fm.code)
                fm.consts = cr.rebaseConsts(fm.consts)
                fm.ics = cr.rebaseICs(fm.ics)
                fm.strPool = UnsafePointer(cr.module.strPoolBuf)
                fm.atomMap = UnsafePointer(cr.module.atomMapBuf)
                fm.litBuf = cr.module.litBufPtr.map { UnsafePointer($0) }
            }
            funcMetaPtr[i] = fm
            if let regPtr = funcAotRegFnsPtr, i < funcAotRegFnsCap, fm.aotFn == nil {
                regPtr[i] = nil
            }
        }
        if let regPtr = funcAotRegFnsPtr, funcCount > fCount {
            let clearEnd = min(funcCount, funcAotRegFnsCap)
            for i in fCount..<clearEnd { regPtr[i] = nil }
        }
        funcCount = fCount
        cachedFuncNameIds = cp.cachedFuncNameIds

        mappedSlotCount = cp.mappedSlotCount
        if cp.mappedSlotCount > 0 {
            ensureMappedSlotsCapacity(cp.mappedSlotCount)
            if let dst = mappedFuncSlotsPtr {
                cp.mappedFuncSlots.withUnsafeBufferPointer { buf in
                    if let src = buf.baseAddress {
                        memcpy(dst, src, cp.mappedSlotCount * MemoryLayout<UInt32>.stride)
                    }
                }
            }
        }
        statePtr.pointee.mappedSlotCount = UInt32(cp.mappedSlotCount)

        if cp.hasPrimaryMappedModule, Int(cp.mappedModIndex) < restoredModules.count {
            let primary = restoredModules[Int(cp.mappedModIndex)]
            statePtr.pointee.mappedFuncTable = cp.mappedFuncTable
            statePtr.pointee.mappedBaseFnId = cp.mappedBaseFnId
            statePtr.pointee.mappedFuncCount = cp.mappedFuncCount
            statePtr.pointee.mappedRealmPad = cp.mappedRealmPad
            statePtr.pointee.mappedCodeSection = cp.mappedCodeSection
            statePtr.pointee.mappedConstSection = cp.mappedConstSection
            statePtr.pointee.mappedStrPool = primary.strPoolBuf
            statePtr.pointee.mappedAtomMap = UnsafePointer(primary.atomMapBuf)
            statePtr.pointee.mappedLitBuf = primary.litBufPtr.map { UnsafePointer($0) }
            statePtr.pointee.mappedStringTable = cp.mappedStringTable
            statePtr.pointee.mappedUtf8Blob = cp.mappedUtf8Blob
            statePtr.pointee.mappedFuncOverflow = cp.mappedFuncOverflow
            statePtr.pointee.mappedFuncOverflowCount = cp.mappedFuncOverflowCount
            statePtr.pointee.mappedModIndex = cp.mappedModIndex
            statePtr.pointee.mappedTotalCodeWords = cp.mappedTotalCodeWords
            statePtr.pointee.mappedTotalConsts = cp.mappedTotalConsts
            statePtr.pointee.mappedStringCount = cp.mappedStringCount
            statePtr.pointee.mappedAtomCount = cp.mappedAtomCount
            statePtr.pointee.mappedUtf8BlobSize = cp.mappedUtf8BlobSize
            statePtr.pointee.mappedStrMinIdx = UInt32.max
            statePtr.pointee.mappedStrMaxIdx = 0
        } else {
            statePtr.pointee.mappedFuncTable = nil
            statePtr.pointee.mappedBaseFnId = 0
            statePtr.pointee.mappedFuncCount = 0
            statePtr.pointee.mappedRealmPad = 0
            statePtr.pointee.mappedCodeSection = nil
            statePtr.pointee.mappedConstSection = nil
            statePtr.pointee.mappedStrPool = nil
            statePtr.pointee.mappedAtomMap = nil
            statePtr.pointee.mappedLitBuf = nil
            statePtr.pointee.mappedStringTable = nil
            statePtr.pointee.mappedUtf8Blob = nil
            statePtr.pointee.mappedFuncOverflow = nil
            statePtr.pointee.mappedFuncOverflowCount = 0
            statePtr.pointee.mappedModIndex = 0
            statePtr.pointee.mappedTotalCodeWords = 0
            statePtr.pointee.mappedTotalConsts = 0
            statePtr.pointee.mappedStringCount = 0
            statePtr.pointee.mappedAtomCount = 0
            statePtr.pointee.mappedUtf8BlobSize = 0
            statePtr.pointee.mappedStrMinIdx = UInt32.max
            statePtr.pointee.mappedStrMaxIdx = 0
        }

        // 5. Restore lazy property tables & realms (sharing one groupMap so per-realm
        // typedArraysLazyGroup references match the cloned lazyPropertyTables).
        symPrimAtom = cp.symPrimAtom
        lazyPropsAtom = cp.lazyPropsAtom
        shapes.lazyPropsAtom = cp.lazyPropsAtom
        for oldTable in lazyPropertyTables {
            oldTable?.releaseAll()
        }
        var restoreGroupMap: [ObjectIdentifier: LazyPropertyGroup] = [:]
        func cloneGroupForRestore(_ g: LazyPropertyGroup?) -> LazyPropertyGroup? {
            guard let g else { return nil }
            let gid = ObjectIdentifier(g)
            if let existing = restoreGroupMap[gid] { return existing }
            let c = g.clone()
            restoreGroupMap[gid] = c
            return c
        }
        lazyPropertyTables = cp.lazyPropertyTables.map {
            $0?.clone(groupMap: &restoreGroupMap, includeReleaseHooks: false)
        }
        freeLazyPropertyIds = cp.freeLazyPropertyIds
        activeLazyTableCount = cp.activeLazyTableCount
        var restoredActiveRealm = cp.activeRealm
        restoredActiveRealm.typedArraysLazyGroup = cloneGroupForRestore(cp.activeRealm.typedArraysLazyGroup)
        realms = cp.realms.map { r in
            var copy = r
            copy.typedArraysLazyGroup = cloneGroupForRestore(r.typedArraysLazyGroup)
            return copy
        }
        applyRealmState(restoredActiveRealm)
        activeRealmTypedArraysGroup = cloneGroupForRestore(cp.activeRealmTypedArraysGroup)
        if activeLazyTableCount > 0 {
            heap.hasActiveWeakRefs = true
        }

        // 6. Restore VM-wide registries & metadata.
        templateSites = cp.templateSites
        nurseryTemplateSiteKeys.removeAll(keepingCapacity: true)
        nextPrivateKeyId = cp.nextPrivateKeyId
        argumentsShapes = cp.argumentsShapes
        mappedArgTransitions = cp.mappedArgTransitions
        mappedArgAtoms = cp.mappedArgAtoms
        assignShapeCounts = cp.assignShapeCounts
        regExpShapeId = cp.regExpShapeId
        regExpFlagsStrings = cp.regExpFlagsStrings
        reSourceAtomId = cp.reSourceAtomId
        reFlagsAtomId = cp.reFlagsAtomId
        lastIndexAtomId = cp.lastIndexAtomId
        dateShapeId = cp.dateShapeId
        defaultPromiseCtor = cp.defaultPromiseCtor
        promiseShapeId = cp.promiseShapeId
        promiseRecShapeId = cp.promiseRecShapeId
        pristinePromiseProtoShape = cp.pristinePromiseProtoShape
        pristinePromiseProtoCtorSlot = cp.pristinePromiseProtoCtorSlot
        hasPendingJSException = false
        jsonSawBoxedPrimitive = cp.jsonSawBoxedPrimitive

        nextSymbolId = cp.nextSymbolId
        globalSymbolRegistry = cp.globalSymbolRegistry
        wellKnownSymbols = cp.wellKnownSymbols
        oldSymbolByAtomId = cp.oldSymbolByAtomId
        localSymbolByAtomId.removeAll(keepingCapacity: true)

        statePtr.pointee.microtaskHead = 0
        statePtr.pointee.microtaskTail = 0
        if !cp.microtaskQueue.isEmpty {
            for job in cp.microtaskQueue {
                appendMicrotaskEntry(ChMicrotaskEntry(
                    callback: job.callback.raw,
                    arg0: job.arg0.raw,
                    swallowJSException: job.swallowJSException ? 1 : 0,
                    pad: job.flags
                ))
            }
        }
        keptAliveValues = cp.keptAliveValues
        pendingFinalizerJobs = cp.pendingFinalizerJobs
        if isFork {
            if cp.hasEventLoop {
                _eventLoop = JSEventLoop()
            } else {
                _eventLoop = nil
            }
        } else if let loop = _eventLoop {
            loop.timers.clearAll(on: self)
        }

        // 7. Restore independent clones of ES6 collections.
        var restoredMaps: [UInt32: JSMapBacking] = [:]
        restoredMaps.reserveCapacity(cp.mapBackings.count)
        for (id, b) in cp.mapBackings { restoredMaps[id] = b.clone() }
        mapBackings = restoredMaps

        var restoredSets: [UInt32: JSSetBacking] = [:]
        restoredSets.reserveCapacity(cp.setBackings.count)
        for (id, b) in cp.setBackings { restoredSets[id] = b.clone() }
        setBackings = restoredSets

        var restoredWeakMaps: [UInt32: JSWeakMapBacking] = [:]
        restoredWeakMaps.reserveCapacity(cp.weakMapBackings.count)
        for (id, b) in cp.weakMapBackings { restoredWeakMaps[id] = b.clone() }
        weakMapBackings = restoredWeakMaps
        var restoredWeakSets: [UInt32: JSWeakSetBacking] = [:]
        restoredWeakSets.reserveCapacity(cp.weakSetBackings.count)
        for (id, b) in cp.weakSetBackings { restoredWeakSets[id] = b.clone() }
        weakSetBackings = restoredWeakSets
        weakRefBackings = cp.weakRefBackings
        lazyErrorStacks = cp.lazyErrorStacks
        nextLazyErrorStackId = cp.nextLazyErrorStackId
        finalizationRegistryBackings = cp.finalizationRegistryBackings
        arrayExpandos = cp.arrayExpandos
        nextCollectionId = cp.nextCollectionId
        collectionIdAtomCached = cp.collectionIdAtomCached
        collectionShape = cp.collectionShape
        dataPropDescShape = cp.dataPropDescShape
        accessorPropDescShape = cp.accessorPropDescShape

        pristineRegExpProtoShape = cp.pristineRegExpProtoShape
        pristineRegExpProtoExecSlot = cp.pristineRegExpProtoExecSlot
        defaultRegExpExecNativeId = cp.defaultRegExpExecNativeId
        pristineRegExpProtoReplaceSlot = cp.pristineRegExpProtoReplaceSlot
        defaultRegExpReplaceNativeId = cp.defaultRegExpReplaceNativeId
        pristineRegExpProtoSplitSlot = cp.pristineRegExpProtoSplitSlot
        defaultRegExpSplitNativeId = cp.defaultRegExpSplitNativeId
        pristineRegExpProtoMatchSlot = cp.pristineRegExpProtoMatchSlot
        defaultRegExpMatchNativeId = cp.defaultRegExpMatchNativeId
        pristineRegExpProtoCtorSlot = cp.pristineRegExpProtoCtorSlot
        pristineRegExpCtorShape = cp.pristineRegExpCtorShape
        regExpResultExpandoShapeId = cp.regExpResultExpandoShapeId
        regExpProtoAccessorsMutated = cp.regExpProtoAccessorsMutated
        // Conservative reset of derived fast-path slots on cross-VM restore (recomputed below if needed).
        regExpCtorSpeciesSlot = .max
        regExpCtorSpeciesGetterId = CH_NO_ACCESSOR_FN
        pristineIteratorProtoIterSlot = .max
        asyncGenShapeId = 0
        asyncAwaitMarkerShapeId = 0
        agFinishNativeId = .max
        dvByteLengthAccId = CH_NO_ACCESSOR_FN
        dvByteOffsetAccId = CH_NO_ACCESSOR_FN
        cStateDirty = true

        // lazyPropertyTables and realms were restored together in step 5.
        externalMemoryPressureBytes = cp.externalMemoryPressureBytes
        oldIntrinsicRoots = cp.oldIntrinsicRoots
        moduleImportMetas = cp.moduleImportMetas
        moduleNamespaceCache = cp.moduleNamespaceCache
        intlBackings = cp.intlBackings
        nextIntlBackingId = cp.nextIntlBackingId

        if !isFork {
            hostRootSlots = cp.hostRootSlots
            freeHostRootSlots = cp.freeHostRootSlots
            activeHostRootCount = cp.activeHostRootCount
        } else {
            hostRootSlots.removeAll(keepingCapacity: false)
            freeHostRootSlots.removeAll(keepingCapacity: false)
            activeHostRootCount = 0
        }

        // 8. Restore Swift host objects, class metadata, and fast C-ABI accessors.
        hostObjects = cp.hostObjects
        freeHostIds = cp.freeHostIds
        liveHostCount = cp.liveHostCount
        hostIdentityMap = cp.hostIdentityMap
        if hostObjects.count > hostPtrCap {
            let newCap = max(hostPtrCap * 2, hostObjects.count)
            hostPtrBuf.deallocate()
            hostPtrBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: newCap)
            hostPtrCap = newCap
            statePtr.pointee.hostPtrs = hostPtrBuf
        }
        hostPtrBuf.initialize(repeating: nil, count: hostPtrCap)
        for i in 0..<hostObjects.count {
            if let obj = hostObjects[i] {
                hostPtrBuf[i] = Unmanaged.passUnretained(obj).toOpaque()
            }
        }
        statePtr.pointee.hostPtrCount = UInt32(hostObjects.count)

        if cp.fastGetters.count > fastGetterCap {
            let newCap = max(fastGetterCap * 2, cp.fastGetters.count)
            fastGetterBuf.deallocate()
            fastGetterBuf = UnsafeMutablePointer<ChFastGetterFn?>.allocate(capacity: newCap)
            fastGetterCap = newCap
            statePtr.pointee.fastGetters = fastGetterBuf
        }
        fastGetterBuf.initialize(repeating: nil, count: fastGetterCap)
        for i in 0..<cp.fastGetters.count { fastGetterBuf[i] = cp.fastGetters[i] }
        fastGetterCount = cp.fastGetters.count
        statePtr.pointee.fastGetterCount = UInt32(fastGetterCount)

        if cp.fastSetters.count > fastSetterCap {
            let newCap = max(fastSetterCap * 2, cp.fastSetters.count)
            fastSetterBuf.deallocate()
            fastSetterBuf = UnsafeMutablePointer<ChFastSetterFn?>.allocate(capacity: newCap)
            fastSetterCap = newCap
            statePtr.pointee.fastSetters = fastSetterBuf
        }
        fastSetterBuf.initialize(repeating: nil, count: fastSetterCap)
        for i in 0..<cp.fastSetters.count { fastSetterBuf[i] = cp.fastSetters[i] }
        fastSetterCount = cp.fastSetters.count
        statePtr.pointee.fastSetterCount = UInt32(fastSetterCount)

        swiftClasses = cp.swiftClasses
        derivedHostShapes = cp.derivedHostShapes

        // 9. Restore native function & accessor tables. A fork gets the compiler of the source
        // VM; a rollback keeps the one that this VM has now. The cached modules are gone.
        if isFork { dynamicCodeCompiler = cp.dynamicCodeCompiler }
        dynamicCodeCache.removeAll()
        nativeFunctions = cp.nativeFunctions
        nativeFnMeta = cp.nativeFnMeta
        nativeConstructors = cp.nativeConstructors
        nativeFnCustomProto = cp.nativeFnCustomProto
        nurseryNativeFnProtoKeys.removeAll(keepingCapacity: true)
        nativeFnRealm = cp.nativeFnRealm
        nativeCtorProtoKind = cp.nativeCtorProtoKind
        accessorJSValues = cp.accessorJSValues
        nurseryAccessorKeys.removeAll(keepingCapacity: true)
        boundFnCallId = cp.boundFnCallId
        boundFnCtorId = cp.boundFnCtorId
        boundFnShape = cp.boundFnShape
        builtinNativeCount = cp.builtinNativeCount
        webGlobalsInstalled = cp.webGlobalsInstalled
        nativeFnSnapshotKeys = cp.nativeFnSnapshotKeys
        modNsTrapsBaseIdx = cp.modNsTrapsBaseIdx

        canBlock = cp.canBlock
        dynamicImportHandler = cp.dynamicImportHandler
        evalSourceHandler = cp.evalSourceHandler
        onRealmCreated = cp.onRealmCreated

        // 10. Restore ChVmState scalar invariants & canonical strings.
        statePtr.pointee.typeofUndefined = cp.typeofUndefined
        statePtr.pointee.typeofBoolean = cp.typeofBoolean
        statePtr.pointee.typeofNumber = cp.typeofNumber
        statePtr.pointee.typeofString = cp.typeofString
        statePtr.pointee.typeofObject = cp.typeofObject
        statePtr.pointee.typeofFunction = cp.typeofFunction
        statePtr.pointee.typeofSymbol = cp.typeofSymbol
        statePtr.pointee.typeofBigInt = cp.typeofBigInt
        statePtr.pointee.doneStr = cp.doneStr
        for c in 0..<128 {
            asciiCharStringsBuf[c] = cp.asciiCharStrings[c]
        }
        statePtr.pointee.arrayPushNativeId = cp.arrayPushNativeId
        statePtr.pointee.pristineArrayProtoShape = cp.pristineArrayProtoShape
        statePtr.pointee.pristineObjectProtoShape = cp.pristineObjectProtoShape
        statePtr.pointee.safeArrayProtoShape = cp.safeArrayProtoShape
        statePtr.pointee.safeObjectProtoShape = cp.safeObjectProtoShape
        statePtr.pointee.arrayIterShape = cp.arrayIterShape
        statePtr.pointee.iterResultShape = cp.iterResultShape
        statePtr.pointee.pristineArrayProtoIterSlot = cp.pristineArrayProtoIterSlot
        statePtr.pointee.pristineArrayIterProtoShape = cp.pristineArrayIterProtoShape
        statePtr.pointee.pristineIteratorProtoShape = cp.pristineIteratorProtoShape
        statePtr.pointee.pristineArrayIterProtoNextSlot = cp.pristineArrayIterProtoNextSlot
        statePtr.pointee.arrayCtorNativeId = cp.arrayCtorNativeId
        statePtr.pointee.pristineArrayProtoCtorSlot = cp.pristineArrayProtoCtorSlot
        statePtr.pointee.pristineArrayCtorPropsShape = cp.pristineArrayCtorPropsShape
        statePtr.pointee.pristineArrayCtorSpeciesSlot = cp.pristineArrayCtorSpeciesSlot
        statePtr.pointee.arraySpeciesGetterId = cp.arraySpeciesGetterId
        statePtr.pointee.boundFnShape = cp.boundFnShape
        statePtr.pointee.hasInstanceDefined = cp.hasInstanceDefined
        statePtr.pointee.collShape = cp.collShape
        statePtr.pointee.genShapeId = cp.genShapeId
        statePtr.pointee.hasUserNativeProto = cp.hasUserNativeProto
        statePtr.pointee.exception = CH_ETAG_UNDEFINED
        statePtr.pointee.exceptionPauseReported = 0

        let argsShapeCount = cp.argsShapes.count
        withUnsafeMutablePointer(to: &statePtr.pointee.argsShapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UInt32.self, capacity: argsShapeCount) { ptr in
                for i in 0..<argsShapeCount {
                    ptr[i] = cp.argsShapes[i]
                }
            }
        }

        if isFork {
            statePtr.pointee.hasFuelLimit = 0
            statePtr.pointee.fuelBudgetLeft = 0
            statePtr.pointee.fuelSpent = 0
        } else {
            statePtr.pointee.hasFuelLimit = cp.hasFuelLimit
            statePtr.pointee.fuelBudgetLeft = cp.fuelBudgetLeft
            statePtr.pointee.fuelSpent = cp.fuelSpent
        }

        let hasEph = !mapBackings.isEmpty || !setBackings.isEmpty || !weakMapBackings.isEmpty
            || !arrayExpandos.isEmpty || !finalizationRegistryBackings.isEmpty
        heap.hasActiveEphemerons = hasEph
        heap.hasActiveWeakRefs = hasEph || !weakSetBackings.isEmpty || !weakRefBackings.isEmpty
            || !lazyErrorStacks.isEmpty || !hostIdentityMap.isEmpty || activeWeakObjectCount > 0

        invalidatePICs()
        syncToC()
    }

    func resetEphemeralCachesForSnapshot() {
        ch_json_cache_destroy(statePtr)
        clearForInCache()
        clearObjectKeysCache()
        clearSymbolForCache()
        clearUTF16DecodeCache()

        if let buf = collCacheBuf {
            memset(buf, 0, Int(CH_COLL_CACHE_SIZE) * MemoryLayout<ChCollCacheEntry>.stride)
            for i in collCacheOwners.indices { collCacheOwners[i] = nil }
        }
        for i in mapBackingCache.indices { mapBackingCache[i] = (0, nil) }
        for i in weakSetBackingCache.indices { weakSetBackingCache[i] = (0, nil) }
        for i in setBackingCache.indices { setBackingCache[i] = (0, nil) }
        for i in weakMapBackingCache.indices { weakMapBackingCache[i] = (0, nil) }

        if let buf = byValGetBuf {
            memset(buf, 0, Int(CH_BYVAL_CACHE_SIZE) * MemoryLayout<ChByValEntry>.stride)
        }
        if let buf = byValSetBuf {
            memset(buf, 0, Int(CH_BYVAL_CACHE_SIZE) * MemoryLayout<ChByValEntry>.stride)
        }
        if let buf = byValDefineBuf {
            memset(buf, 0, Int(CH_BYVAL_CACHE_SIZE) * MemoryLayout<ChByValEntry>.stride)
        }
        if let buf = ownKeyCacheBuf {
            memset(buf, 0, Int(CH_OWNKEY_CACHE_SIZE) * MemoryLayout<ChOwnKeyEntry>.stride)
        }
        if let buf = absentCacheBuf {
            memset(buf, 0, Int(CH_ABSENT_CACHE_SIZE) * MemoryLayout<ChAbsentCacheEntry>.stride)
        }
        if let buf = globalCacheBuf {
            memset(buf, 0, Int(CH_GLOBAL_CACHE_SIZE) * MemoryLayout<ChGlobalCacheEntry>.stride)
        }
        if let buf = megaGetCacheBuf {
            memset(buf, 0, Int(CH_MEGA_GET_SIZE) * MemoryLayout<ChMegaGetEntry>.stride)
        }
        if let buf = megaSetCacheBuf {
            memset(buf, 0, Int(CH_MEGA_SET_SIZE) * MemoryLayout<ChMegaSetEntry>.stride)
        }
        if let buf = objRestCacheBuf {
            memset(buf, 0, Int(CH_OBJ_REST_CACHE_SIZE) * MemoryLayout<ChObjRestEntry>.stride)
        }
        if let buf = assignMergeCacheBuf {
            memset(buf, 0, Int(CH_ASSIGN_MERGE_CACHE_SIZE) * MemoryLayout<ChAssignMergeEntry>.stride)
        }
        if let buf = freezeCacheBuf {
            memset(buf, 0, Int(CH_FREEZE_CACHE_SIZE) * MemoryLayout<ChFreezeCacheEntry>.stride)
        }
        if let buf = statePtr.pointee.shapeViewCache {
            memset(buf, 0, Int(CH_SHAPE_VIEW_CACHE_SIZE) * MemoryLayout<ChShapeViewEntry>.stride)
        }
        statePtr.pointee.nurserySettled = 0
        statePtr.pointee.toPropKeyAtom = internAtom("__ch_to_prop_key")

        let zeroTuple: (UnsafeMutableRawPointer, Int) -> Void = { ptr, size in
            _ = memset(ptr, 0, size)
        }
        withUnsafeMutablePointer(to: &statePtr.pointee.argsMapCache) {
            zeroTuple($0, MemoryLayout.size(ofValue: $0.pointee))
        }
        withUnsafeMutablePointer(to: &statePtr.pointee.assignShapes) {
            zeroTuple($0, MemoryLayout.size(ofValue: $0.pointee))
        }
        withUnsafeMutablePointer(to: &statePtr.pointee.dataDescShapes) {
            zeroTuple($0, MemoryLayout.size(ofValue: $0.pointee))
        }
        withUnsafeMutablePointer(to: &statePtr.pointee.longDefineCache) {
            zeroTuple($0, MemoryLayout.size(ofValue: $0.pointee))
        }
        withUnsafeMutablePointer(to: &statePtr.pointee.ctorInitCache) {
            zeroTuple($0, MemoryLayout.size(ofValue: $0.pointee))
        }
        withUnsafeMutablePointer(to: &statePtr.pointee.ctorPlanCache) {
            zeroTuple($0, MemoryLayout.size(ofValue: $0.pointee))
        }

        oldGenRegExpCacheEpoch = -1
        if let buf = regExpFastCacheBuf {
            memset(buf, 0, Int(CH_REGEXP_FAST_CACHE_SIZE) * MemoryLayout<ChRegExpFastEntry>.stride)
        }
        statePtr.pointee.regExpCacheEpoch = UInt32.max
        // @ref LLP 0004#opt-in-arm64-runtime-jit -- Clear VM-private JIT pointers and hotness on checkpoint restore
        chamois_jit_reset(statePtr)
        collectionSlotCache = (.max, 0)
        descriptorFieldAtomsCache = nil
        for i in descShapeCache.indices { descShapeCache[i] = DescShapeLayout() }
        for i in boundNameCache.indices { boundNameCache[i] = (UInt32.max, JSValue.undefined) }
    }
}

extension LockedJSVM {
    /// Captures an immutable, `Sendable` checkpoint of the underlying locked VM.
    public func checkpoint(drainMicrotasks: Bool = true) throws -> VMCheckpoint {
        try withVM { vm in
            try vm.checkpoint(drainMicrotasks: drainMicrotasks)
        }
    }

    /// Atomically rewinds the underlying locked VM back to `checkpoint`.
    public func rollback(to checkpoint: VMCheckpoint) throws {
        try withVM { vm in
            try vm.rollback(to: checkpoint)
        }
    }

    /// Forks a new independent `LockedJSVM` from this VM's current quiescent state.
    public func fork(drainMicrotasks: Bool = true) throws -> LockedJSVM {
        let cp = try checkpoint(drainMicrotasks: drainMicrotasks)
        let cfg = JSVMConfiguration(
            threadSafety: .locked,
            validateForeignValues: cp.sourceConfiguration.validateForeignValues,
            skipBytecodeChecksum: cp.sourceConfiguration.skipBytecodeChecksum,
            autoAttachStaticAOT: cp.sourceConfiguration.autoAttachStaticAOT
        )
        return LockedJSVM(try cp.fork(configuration: cfg))
    }
}
