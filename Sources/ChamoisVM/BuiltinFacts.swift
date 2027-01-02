import CChamoisABI
import ChamoisCore

// @ref LLP 0006#in-memory-checkpoints-rollback-and-fork -- A VM without its own bootstrap (fork, .chsnap) must get these facts from the source VM
/// Facts about the built-in objects that the installation code records: atoms, shapes, slots, and
/// functions that the fast paths compare with. A VM from `VMCheckpoint.fork()` or from a `.chsnap`
/// file does not run the installation code, so it gets the facts of the source VM. Without them its
/// results are correct only as long as no fast path uses the default value of a field, and all
/// operations on promises, Maps, Sets, and iterators take the slow path.
///
/// `SnapshotTests.forksKeepBuiltinFacts` compares all scalar fields of a VM and its forks. When it
/// fails for a new field, add the field here (or, for the prototypes of a realm, to `RealmState`).
struct BuiltinFacts {
    // Fields of `JSVM`
    var thenAtomCached: UInt32 = 0
    var lengthAtomCached: UInt32 = 0
    var dataViewByteLengthAtom: UInt32 = 0
    var dataViewByteOffsetAtom: UInt32 = 0
    var promiseShapeId: UInt32 = 0
    var promiseRecShapeId: UInt32 = 0
    var pristinePromiseProtoShape: UInt32 = 0
    var pristinePromiseProtoCtorSlot: UInt32 = .max
    var pristinePromiseCtorShape: UInt32 = 0
    var pristinePromiseCtorResolveSlot: UInt32 = .max
    var promiseBoxShapeId: UInt32 = 0
    var pristinePromiseProtoThenSlot: UInt32 = .max
    var pristinePromiseCtorSpeciesSlot: UInt32 = .max
    var pristinePromiseCtorSpeciesGetterId: UInt32 = CH_NO_ACCESSOR_FN
    var asyncGenShapeId: UInt32 = 0
    var asyncAwaitMarkerShapeId: UInt32 = 0
    var agFinishNativeId: UInt32 = .max
    var dvByteLengthAccId: UInt32 = CH_NO_ACCESSOR_FN
    var dvByteOffsetAccId: UInt32 = CH_NO_ACCESSOR_FN
    var mapIterShapeId: UInt32 = 0
    var setIterShapeId: UInt32 = 0
    var stringIterShapeId: UInt32 = 0
    var pristineMapProtoShape: UInt32 = 0
    var pristineSetProtoShape: UInt32 = 0
    var pristineMapProtoIterSlot: UInt32 = .max
    var pristineSetProtoIterSlot: UInt32 = .max
    var pristineMapProtoSetSlot: UInt32 = .max
    var pristineSetProtoAddSlot: UInt32 = .max
    var pristineMapIterProtoShape: UInt32 = 0
    var pristineMapIterProtoNextSlot: UInt32 = .max
    var pristineSetIterProtoNextSlot: UInt32 = .max
    var pristineIteratorProtoIterSlot: UInt32 = .max
    var regExpCtorSpeciesSlot: UInt32 = .max
    var regExpCtorSpeciesGetterId: UInt32 = CH_NO_ACCESSOR_FN
    var defaultPromiseCtor: JSValue = .undefined
    var promiseSettleFn: JSValue = .undefined
    var defaultMapEntriesFn: JSValue = .undefined
    var defaultFnApplyFn: JSValue = .undefined

    // Fields of `ChVmState` that have no copy in `JSVM`
    var iteratorAtom: UInt32 = 0
    var nextAtom: UInt32 = 0
    var doneAtom: UInt32 = 0
    var valueAtom: UInt32 = 0
    /// Not in the `.chsnap` file: 0 there, and `apply` looks it up.
    var returnAtom: UInt32 = 0
    var toPropKeyAtom: UInt32 = 0
    var mapSizeGetterId: UInt32 = CH_NO_ACCESSOR_FN
    var setSizeGetterId: UInt32 = CH_NO_ACCESSOR_FN
    /// Not in the `.chsnap` file: `.max` there, and `apply` looks them up from `pristineSetProtoShape`.
    var setProtoSizeSlot: UInt32 = .max
    var setProtoHasSlot: UInt32 = .max
    var setProtoKeysSlot: UInt32 = .max

    init() {}

    init(of vm: JSVM) {
        thenAtomCached = vm.thenAtomCached
        lengthAtomCached = vm.lengthAtomCached
        dataViewByteLengthAtom = vm.dataViewByteLengthAtom
        dataViewByteOffsetAtom = vm.dataViewByteOffsetAtom
        promiseShapeId = vm.promiseShapeId
        promiseRecShapeId = vm.promiseRecShapeId
        pristinePromiseProtoShape = vm.pristinePromiseProtoShape
        pristinePromiseProtoCtorSlot = vm.pristinePromiseProtoCtorSlot
        pristinePromiseCtorShape = vm.pristinePromiseCtorShape
        pristinePromiseCtorResolveSlot = vm.pristinePromiseCtorResolveSlot
        promiseBoxShapeId = vm.promiseBoxShapeId
        pristinePromiseProtoThenSlot = vm.pristinePromiseProtoThenSlot
        pristinePromiseCtorSpeciesSlot = vm.pristinePromiseCtorSpeciesSlot
        pristinePromiseCtorSpeciesGetterId = vm.pristinePromiseCtorSpeciesGetterId
        asyncGenShapeId = vm.asyncGenShapeId
        asyncAwaitMarkerShapeId = vm.asyncAwaitMarkerShapeId
        agFinishNativeId = vm.agFinishNativeId
        dvByteLengthAccId = vm.dvByteLengthAccId
        dvByteOffsetAccId = vm.dvByteOffsetAccId
        mapIterShapeId = vm.mapIterShapeId
        setIterShapeId = vm.setIterShapeId
        stringIterShapeId = vm.stringIterShapeId
        pristineMapProtoShape = vm.pristineMapProtoShape
        pristineSetProtoShape = vm.pristineSetProtoShape
        pristineMapProtoIterSlot = vm.pristineMapProtoIterSlot
        pristineSetProtoIterSlot = vm.pristineSetProtoIterSlot
        pristineMapProtoSetSlot = vm.pristineMapProtoSetSlot
        pristineSetProtoAddSlot = vm.pristineSetProtoAddSlot
        pristineMapIterProtoShape = vm.pristineMapIterProtoShape
        pristineMapIterProtoNextSlot = vm.pristineMapIterProtoNextSlot
        pristineSetIterProtoNextSlot = vm.pristineSetIterProtoNextSlot
        pristineIteratorProtoIterSlot = vm.pristineIteratorProtoIterSlot
        regExpCtorSpeciesSlot = vm.regExpCtorSpeciesSlot
        regExpCtorSpeciesGetterId = vm.regExpCtorSpeciesGetterId
        defaultPromiseCtor = vm.defaultPromiseCtor
        promiseSettleFn = vm.promiseSettleFn
        defaultMapEntriesFn = vm.defaultMapEntriesFn
        defaultFnApplyFn = vm.defaultFnApplyFn
        let st = vm.statePtr
        iteratorAtom = st.pointee.iteratorAtom
        nextAtom = st.pointee.nextAtom
        doneAtom = st.pointee.doneAtom
        valueAtom = st.pointee.valueAtom
        returnAtom = st.pointee.returnAtom
        toPropKeyAtom = st.pointee.toPropKeyAtom
        mapSizeGetterId = st.pointee.mapSizeGetterId
        setSizeGetterId = st.pointee.setSizeGetterId
        setProtoSizeSlot = st.pointee.setProtoSizeSlot
        setProtoHasSlot = st.pointee.setProtoHasSlot
        setProtoKeysSlot = st.pointee.setProtoKeysSlot
    }

    /// Call this after the restore of the heap, the atom table, and the shapes, and before `syncToC`.
    func apply(to vm: JSVM) {
        vm.thenAtomCached = thenAtomCached
        vm.lengthAtomCached = lengthAtomCached
        vm.dataViewByteLengthAtom = dataViewByteLengthAtom
        vm.dataViewByteOffsetAtom = dataViewByteOffsetAtom
        vm.promiseShapeId = promiseShapeId
        vm.promiseRecShapeId = promiseRecShapeId
        vm.pristinePromiseProtoShape = pristinePromiseProtoShape
        vm.pristinePromiseProtoCtorSlot = pristinePromiseProtoCtorSlot
        vm.pristinePromiseCtorShape = pristinePromiseCtorShape
        vm.pristinePromiseCtorResolveSlot = pristinePromiseCtorResolveSlot
        vm.promiseBoxShapeId = promiseBoxShapeId
        vm.pristinePromiseProtoThenSlot = pristinePromiseProtoThenSlot
        vm.pristinePromiseCtorSpeciesSlot = pristinePromiseCtorSpeciesSlot
        vm.pristinePromiseCtorSpeciesGetterId = pristinePromiseCtorSpeciesGetterId
        vm.asyncGenShapeId = asyncGenShapeId
        vm.asyncAwaitMarkerShapeId = asyncAwaitMarkerShapeId
        vm.agFinishNativeId = agFinishNativeId
        vm.dvByteLengthAccId = dvByteLengthAccId
        vm.dvByteOffsetAccId = dvByteOffsetAccId
        vm.mapIterShapeId = mapIterShapeId
        vm.setIterShapeId = setIterShapeId
        vm.stringIterShapeId = stringIterShapeId
        vm.pristineMapProtoShape = pristineMapProtoShape
        vm.pristineSetProtoShape = pristineSetProtoShape
        vm.pristineMapProtoIterSlot = pristineMapProtoIterSlot
        vm.pristineSetProtoIterSlot = pristineSetProtoIterSlot
        vm.pristineMapProtoSetSlot = pristineMapProtoSetSlot
        vm.pristineSetProtoAddSlot = pristineSetProtoAddSlot
        vm.pristineMapIterProtoShape = pristineMapIterProtoShape
        vm.pristineMapIterProtoNextSlot = pristineMapIterProtoNextSlot
        vm.pristineSetIterProtoNextSlot = pristineSetIterProtoNextSlot
        vm.pristineIteratorProtoIterSlot = pristineIteratorProtoIterSlot
        vm.regExpCtorSpeciesSlot = regExpCtorSpeciesSlot
        vm.regExpCtorSpeciesGetterId = regExpCtorSpeciesGetterId
        vm.defaultPromiseCtor = defaultPromiseCtor
        vm.promiseSettleFn = promiseSettleFn
        vm.defaultMapEntriesFn = defaultMapEntriesFn
        vm.defaultFnApplyFn = defaultFnApplyFn
        let st = vm.statePtr
        st.pointee.iteratorAtom = iteratorAtom
        st.pointee.nextAtom = nextAtom
        st.pointee.doneAtom = doneAtom
        st.pointee.valueAtom = valueAtom
        st.pointee.returnAtom = returnAtom != 0 ? returnAtom : vm.internAtom("return")
        st.pointee.toPropKeyAtom = toPropKeyAtom
        st.pointee.mapSizeGetterId = mapSizeGetterId
        st.pointee.setSizeGetterId = setSizeGetterId
        st.pointee.setProtoSizeSlot = setProtoSizeSlot != .max ? setProtoSizeSlot : (pristineSetProtoShape != 0 ? (vm.shapes.lookupSlot(shapeId: pristineSetProtoShape, atomId: vm.internAtom("size")) ?? .max) : .max)
        st.pointee.setProtoHasSlot = setProtoHasSlot != .max ? setProtoHasSlot : (pristineSetProtoShape != 0 ? (vm.shapes.lookupSlot(shapeId: pristineSetProtoShape, atomId: vm.internAtom("has")) ?? .max) : .max)
        st.pointee.setProtoKeysSlot = setProtoKeysSlot != .max ? setProtoKeysSlot : (pristineSetProtoShape != 0 ? (vm.shapes.lookupSlot(shapeId: pristineSetProtoShape, atomId: vm.internAtom("keys")) ?? .max) : .max)
    }

    /// Visits all fields in the order of the `.chsnap` file.
    mutating func visit(
        _ u32: (inout UInt32) throws -> Void,
        _ value: (inout JSValue) throws -> Void
    ) rethrows {
        try u32(&thenAtomCached)
        try u32(&lengthAtomCached)
        try u32(&dataViewByteLengthAtom)
        try u32(&dataViewByteOffsetAtom)
        try u32(&promiseShapeId)
        try u32(&promiseRecShapeId)
        try u32(&pristinePromiseProtoShape)
        try u32(&pristinePromiseProtoCtorSlot)
        try u32(&pristinePromiseCtorShape)
        try u32(&pristinePromiseCtorResolveSlot)
        try u32(&promiseBoxShapeId)
        try u32(&pristinePromiseProtoThenSlot)
        try u32(&pristinePromiseCtorSpeciesSlot)
        try u32(&pristinePromiseCtorSpeciesGetterId)
        try u32(&asyncGenShapeId)
        try u32(&asyncAwaitMarkerShapeId)
        try u32(&agFinishNativeId)
        try u32(&dvByteLengthAccId)
        try u32(&dvByteOffsetAccId)
        try u32(&mapIterShapeId)
        try u32(&setIterShapeId)
        try u32(&stringIterShapeId)
        try u32(&pristineMapProtoShape)
        try u32(&pristineSetProtoShape)
        try u32(&pristineMapProtoIterSlot)
        try u32(&pristineSetProtoIterSlot)
        try u32(&pristineMapProtoSetSlot)
        try u32(&pristineSetProtoAddSlot)
        try u32(&pristineMapIterProtoShape)
        try u32(&pristineMapIterProtoNextSlot)
        try u32(&pristineSetIterProtoNextSlot)
        try u32(&pristineIteratorProtoIterSlot)
        try u32(&regExpCtorSpeciesSlot)
        try u32(&regExpCtorSpeciesGetterId)
        try value(&defaultPromiseCtor)
        try value(&promiseSettleFn)
        try value(&defaultMapEntriesFn)
        try value(&defaultFnApplyFn)
        try u32(&iteratorAtom)
        try u32(&nextAtom)
        try u32(&doneAtom)
        try u32(&valueAtom)
        try u32(&toPropKeyAtom)
        try u32(&mapSizeGetterId)
        try u32(&setSizeGetterId)
    }
}

/// The Swift functions that settle, make, and await a promise without a call through JavaScript.
/// They take the VM as an argument and capture only values that are the same in all VMs with the same
/// built-in objects, like the native functions of the built-in objects.
struct PromiseHooks {
    let settle: ((JSVM, JSValue, Int, JSValue) throws -> Void)?
    let alloc: ((JSVM) throws -> JSValue)?
    let awaitDirect: ((JSVM, JSValue, JSValue) throws -> Void)?
    let runReaction: ((JSVM, JSValue, Int, JSValue) throws -> Void)?
    let adopt: ((JSVM, JSValue, JSValue) throws -> Void)?

    init(of vm: JSVM) {
        settle = vm.settlePromiseHook
        alloc = vm.allocPromiseHook
        awaitDirect = vm.awaitDirectHook
        runReaction = vm.runReactionHook
        adopt = vm.adoptPromiseHook
    }

    func apply(to vm: JSVM) {
        vm.settlePromiseHook = settle
        vm.allocPromiseHook = alloc
        vm.awaitDirectHook = awaitDirect
        vm.runReactionHook = runReaction
        vm.adoptPromiseHook = adopt
    }
}
