import CChamoisABI
import ChamoisCore

/// Describes a lazy property registered on a normal `CH_CELL_OBJECT`.
///
/// Until first accessed, the property occupies no slot, creates no shape transition, and allocates
/// no `ChNativeFnCell` / `ChAccessorCell` / JSI `HostFunction`. On first access it materializes
/// into a standard own property on the object and thereafter runs on the normal PIC / JIT / AOT
/// fast paths with zero per-access overhead.
// @ref LLP 0003#lazy-properties -- Native lazy properties on normal CH_CELL_OBJECTs (unique lazyPropsAtom slot + hasLazyProps shape bit)
public struct LazyPropertyDescriptor: Sendable {
    public let name: String
    public let attrs: PropAttrs

    public init(name: String, attrs: PropAttrs = .defaultData) {
        self.name = name
        self.attrs = attrs
    }
}

/// Callback invoked at most once when a lazy property is first materialized on `object`.
public typealias LazyPropertyResolver = (_ vm: JSVM, _ object: JSValue, _ atomId: UInt32) throws -> JSValue

/// Shared state for a multi-property lazy initializer (such as a deferred built-in group).
final class LazyPropertyGroup {
    let keyPrefix: String?
    let realmId: UInt32
    let install: (JSVM, Int) throws -> Void
    var installed: Bool = false
    /// Atoms deleted or overwritten on target objects before the group materialized, split by
    /// global vs non-global target so multi-target groups (e.g. `globalObject` + `bigintProto`)
    /// stay accurate regardless of which target triggers materialization.
    var suppressedGlobalAtoms: Set<UInt32> = []
    var suppressedNonGlobalAtoms: Set<UInt32> = []

    init(keyPrefix: String?, realmId: UInt32, install: @escaping (JSVM, Int) throws -> Void) {
        self.keyPrefix = keyPrefix
        self.realmId = realmId
        self.install = install
    }

    func clone() -> LazyPropertyGroup {
        let copy = LazyPropertyGroup(keyPrefix: keyPrefix, realmId: realmId, install: install)
        copy.installed = installed
        copy.suppressedGlobalAtoms = suppressedGlobalAtoms
        copy.suppressedNonGlobalAtoms = suppressedNonGlobalAtoms
        return copy
    }
}

enum LazyPropertyKind {
    case single(attrs: PropAttrs, resolver: LazyPropertyResolver)
    case shared(attrs: PropAttrs, resolverIndex: Int)
    case group(attrs: PropAttrs, group: LazyPropertyGroup)

    @inline(__always)
    var attrs: PropAttrs {
        switch self {
        case .single(let a, _), .shared(let a, _), .group(let a, _):
            return a
        }
    }

    @inline(__always)
    var isActive: Bool {
        if case .group(_, let g) = self {
            return !g.installed
        }
        return true
    }
}

/// Per-object pending lazy property table attached to a `CH_CELL_OBJECT` via its hidden
/// `JSVM.lazyPropsAtomName` slot (storing the 1-based table index as an inline SMI).
final class LazyPropertyTable {
    /// Weak pointer to the owning `CH_CELL_OBJECT` in the heap cage, updated on every GC in
    /// `JSVM.onUpdateWeakRefs` so dead host tables release their contexts deterministically.
    var owner: HeapPtr32
    var entries: [UInt32: LazyPropertyKind] = [:]
    var orderedAtoms: [UInt32] = []
    var sharedResolvers: [LazyPropertyResolver] = []
    var onRelease: [() -> Void] = []
    /// True when this table holds external host/JSI resolvers that cannot be serialized into `.chsnap`.
    var hasHostResolver: Bool = false

    init(owner: HeapPtr32) {
        self.owner = owner
    }

    func clone(groupMap: inout [ObjectIdentifier: LazyPropertyGroup], includeReleaseHooks: Bool) -> LazyPropertyTable {
        let copy = LazyPropertyTable(owner: owner)
        copy.orderedAtoms = orderedAtoms
        copy.sharedResolvers = sharedResolvers
        copy.hasHostResolver = hasHostResolver
        if includeReleaseHooks {
            copy.onRelease = onRelease
        }
        copy.entries.reserveCapacity(entries.count)
        for (atom, kind) in entries {
            switch kind {
            case .single(let attrs, let fn):
                copy.entries[atom] = .single(attrs: attrs, resolver: fn)
            case .shared(let attrs, let idx):
                copy.entries[atom] = .shared(attrs: attrs, resolverIndex: idx)
            case .group(let attrs, let g):
                let gid = ObjectIdentifier(g)
                let cg: LazyPropertyGroup
                if let existing = groupMap[gid] {
                    cg = existing
                } else {
                    cg = g.clone()
                    groupMap[gid] = cg
                }
                copy.entries[atom] = .group(attrs: attrs, group: cg)
            }
        }
        return copy
    }

    func releaseAll() {
        if !onRelease.isEmpty {
            let hooks = onRelease
            onRelease.removeAll(keepingCapacity: false)
            for hook in hooks { hook() }
        }
        entries.removeAll(keepingCapacity: false)
        orderedAtoms.removeAll(keepingCapacity: false)
        sharedResolvers.removeAll(keepingCapacity: false)
    }
}

extension JSVM {
    static let lazyPropsAtomName = "\u{E002}lazyProps"

    // MARK: - Public Native Lazy Property API

    /// Validates that every `atomId` in `atoms` can be registered as a lazy property on `objPtr`
    /// without violating a non-configurable own or pending lazy property. Returns the first
    /// conflicting `atomId`, or `nil` when all atoms are valid.
    func firstNonConfigurableConflictForLazy(objPtr: HeapPtr32, atoms: UnsafeBufferPointer<UInt32>) -> UInt32? {
        let hdr = heap.rawPtr(objPtr).load(as: ChCellHeader.self)
        let shapeId = hdr.extra
        let table = shapes.hasLazyProps(shapeId) ? lazyPropertyTable(for: objPtr, shapeId: shapeId) : nil
        for atomId in atoms {
            if shapes.lookupSlot(shapeId: shapeId, atomId: atomId) != nil {
                if (hdr.flags & UInt8(CH_FLAG_FROZEN)) != 0 || !shapes.attrs(of: shapeId, atomId: atomId).contains(.configurable) {
                    return atomId
                }
            } else if let table, let existing = table.entries[atomId], existing.isActive {
                if !existing.attrs.contains(.configurable) {
                    return atomId
                }
            }
        }
        return nil
    }

    /// Removes an existing configurable own slot `atomId` from a plain `CH_CELL_OBJECT` before
    /// installing a lazy entry for `atomId`, preventing the old own slot from shadowing the lazy
    /// entry or resurrecting it on a subsequent `delete`. Caller must validate configurability first.
    private func removeExistingOwnSlotForLazyLocked(objPtr: HeapPtr32, atomId: UInt32) {
        let raw = heap.rawPtr(objPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard let deletedSlot = shapes.lookupSlot(shapeId: hdr.extra, atomId: atomId) else {
            return
        }
        // @ref LLP 0003#dictionary-shapes -- many deletes give the object a dictionary shape
        let fromShape = shapeBeforeDelete(objPtr, shapeId: hdr.extra)
        let newShape = shapes.transitionDelete(from: fromShape, atomId: atomId)
        if newShape != hdr.extra {
            raw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = newShape
            clearObjectSlot(objPtr, slot: deletedSlot)
            if isPICPrototypeHolder(objPtr) {
                invalidatePICs()
            }
            if pristineRegExpProtoShape != 0 && objPtr == regexpProto {
                regExpProtoAccessorsMutated = true
                statePtr.pointee.regExpProtoMutated = 1
            }
            if (hdr.flags & UInt8(CH_FLAG_ARGUMENTS)) != 0 {
                unmapArgumentIndex(objPtr: objPtr, key: atomName(atomId))
            }
        }
    }

    /// Inserts or updates a pending lazy entry in `table`, preserving first-occurrence key order
    /// for active keys while avoiding duplicate entries in `orderedAtoms` when a previously
    /// materialized or deleted key is registered again.
    @inline(__always)
    private func registerLazyEntry(in table: LazyPropertyTable, atomId: UInt32, kind: LazyPropertyKind) {
        if let existing = table.entries[atomId], existing.isActive {
            table.entries[atomId] = kind
            return
        }
        if let staleIdx = table.orderedAtoms.firstIndex(of: atomId) {
            table.orderedAtoms.remove(at: staleIdx)
        }
        table.orderedAtoms.append(atomId)
        table.entries[atomId] = kind
    }

    /// Register a single lazy property on a normal JS object (`CH_CELL_OBJECT`).
    /// The `resolve` closure runs at most once on first read or descriptor inspection, and the
    /// returned value becomes a regular own property on `object` (full PIC / JIT / AOT speed).
    public func defineLazyProperty(
        on object: JSValue,
        name: String,
        attrs: PropAttrs = .defaultData,
        resolve: @escaping LazyPropertyResolver
    ) throws {
        try withBoundary {
            guard object.isObject, let ptr0 = object.asPtr, !ptr0.isNull else {
                throw VMError.runtimeError("defineLazyProperties requires an object target")
            }
            let hdr0 = heap.rawPtr(ptr0).load(as: ChCellHeader.self)
            guard UInt32(hdr0.kind) == CH_CELL_OBJECT else {
                throw VMError.runtimeError("defineLazyProperties requires a plain JS object (CH_CELL_OBJECT)")
            }
            guard (hdr0.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 else {
                throw VMError.jsException("TypeError: Cannot define lazy property on a non-extensible object")
            }
            var atomId = internAtom(name)
            let conflict = withUnsafePointer(to: &atomId) { ptr in
                firstNonConfigurableConflictForLazy(objPtr: ptr0, atoms: UnsafeBufferPointer(start: ptr, count: 1))
            }
            if let conflict {
                throw VMError.jsException("TypeError: Cannot redefine property: \(atomName(conflict))")
            }
            let objIdx = pushTempRoot(object)
            defer { popTempRoots(to: objIdx) }
            let table = try ensureLazyPropertyTableLocked(for: tempRoot(at: objIdx), isHost: true)
            let curPtr = tempRoot(at: objIdx).asPtr!
            removeExistingOwnSlotForLazyLocked(objPtr: curPtr, atomId: atomId)
            registerLazyEntry(in: table, atomId: atomId, kind: .single(attrs: attrs, resolver: resolve))
        }
    }

    /// Register a batch of lazy properties on a normal JS object (`CH_CELL_OBJECT`) backed by a
    /// single shared resolver closure. Costs one hidden slot and zero upfront `HostFunction` /
    /// `ChNativeFnCell` allocations regardless of property count.
    public func defineLazyProperties(
        on object: JSValue,
        descriptors: [LazyPropertyDescriptor],
        onRelease: (() -> Void)? = nil,
        resolve: @escaping LazyPropertyResolver
    ) throws {
        try withBoundary {
            var releaseOwned = onRelease
            defer { releaseOwned?() }
            guard !descriptors.isEmpty else { return }
            guard object.isObject, let ptr0 = object.asPtr, !ptr0.isNull else {
                throw VMError.runtimeError("defineLazyProperties requires an object target")
            }
            let hdr0 = heap.rawPtr(ptr0).load(as: ChCellHeader.self)
            guard UInt32(hdr0.kind) == CH_CELL_OBJECT else {
                throw VMError.runtimeError("defineLazyProperties requires a plain JS object (CH_CELL_OBJECT)")
            }
            guard (hdr0.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 else {
                throw VMError.jsException("TypeError: Cannot define lazy property on a non-extensible object")
            }
            var atoms: [UInt32] = []
            atoms.reserveCapacity(descriptors.count)
            for desc in descriptors {
                atoms.append(internAtom(desc.name))
            }
            let conflict = atoms.withUnsafeBufferPointer { buf in
                firstNonConfigurableConflictForLazy(objPtr: ptr0, atoms: buf)
            }
            if let conflict {
                throw VMError.jsException("TypeError: Cannot redefine property: \(atomName(conflict))")
            }
            let objIdx = pushTempRoot(object)
            defer { popTempRoots(to: objIdx) }
            let table = try ensureLazyPropertyTableLocked(for: tempRoot(at: objIdx), isHost: true)
            let resolverIndex = table.sharedResolvers.count
            table.sharedResolvers.append(resolve)
            if let hook = releaseOwned {
                table.onRelease.append(hook)
                releaseOwned = nil
            }
            let curPtr = tempRoot(at: objIdx).asPtr!
            table.orderedAtoms.reserveCapacity(table.orderedAtoms.count + descriptors.count)
            for i in 0..<descriptors.count {
                let atomId = atoms[i]
                removeExistingOwnSlotForLazyLocked(objPtr: curPtr, atomId: atomId)
                registerLazyEntry(in: table, atomId: atomId, kind: .shared(attrs: descriptors[i].attrs, resolverIndex: resolverIndex))
            }
        }
    }

    /// Register a batch of lazy properties by pre-interned atom IDs (used by the C++/JSI bridge).
    @discardableResult
    public func defineLazyPropertiesByAtoms(
        on object: JSValue,
        atoms: UnsafeBufferPointer<UInt32>,
        attrs: UnsafeBufferPointer<UInt8>,
        skipPicInvalidate: Bool = false,
        onRelease: (() -> Void)? = nil,
        resolve: @escaping LazyPropertyResolver
    ) throws -> Bool {
        try withBoundary {
            var releaseOwned = onRelease
            defer { releaseOwned?() }
            guard object.isObject, let ptr = object.asPtr, !ptr.isNull else {
                return false
            }
            let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
            guard UInt32(hdr.kind) == CH_CELL_OBJECT,
                  (hdr.flags & UInt8(CH_FLAG_NON_EXTENSIBLE | CH_FLAG_FROZEN)) == 0 else {
                return false
            }
            let count = min(atoms.count, attrs.count)
            if count == 0 {
                return true
            }
            let checkedAtoms = UnsafeBufferPointer(start: atoms.baseAddress, count: count)
            if firstNonConfigurableConflictForLazy(objPtr: ptr, atoms: checkedAtoms) != nil {
                return false
            }
            let objIdx = pushTempRoot(object)
            defer { popTempRoots(to: objIdx) }
            let table = try ensureLazyPropertyTableLocked(
                for: tempRoot(at: objIdx),
                isHost: true,
                skipPicInvalidate: skipPicInvalidate
            )
            let resolverIndex = table.sharedResolvers.count
            table.sharedResolvers.append(resolve)
            if let hook = releaseOwned {
                table.onRelease.append(hook)
                releaseOwned = nil
            }
            let curPtr = tempRoot(at: objIdx).asPtr!
            table.orderedAtoms.reserveCapacity(table.orderedAtoms.count + count)
            for i in 0..<count {
                let atomId = atoms[i]
                let propAttrs = PropAttrs(rawValue: attrs[i] & 0x07)
                removeExistingOwnSlotForLazyLocked(objPtr: curPtr, atomId: atomId)
                registerLazyEntry(in: table, atomId: atomId, kind: .shared(attrs: propAttrs, resolverIndex: resolverIndex))
            }
            return true
        }
    }

    // MARK: - Internal Grouped Lazy Built-ins API

    /// Register a shared lazy initializer group onto one or more normal `CH_CELL_OBJECT` targets
    /// (for example `globalObject`, or both `globalObject` and a built-in prototype).
    @discardableResult
    func defineLazyGroup(
        on object: JSValue,
        keys: [(name: String, attrs: PropAttrs)],
        keyPrefix: String?,
        existingGroup: LazyPropertyGroup? = nil,
        install: @escaping (JSVM, Int) throws -> Void
    ) throws -> LazyPropertyGroup {
        let group = existingGroup ?? LazyPropertyGroup(keyPrefix: keyPrefix, realmId: activeRealmId, install: install)
        let objIdx = pushTempRoot(object)
        defer { popTempRoots(to: objIdx) }
        let table = try ensureLazyPropertyTableLocked(for: tempRoot(at: objIdx), isHost: false)
        table.orderedAtoms.reserveCapacity(table.orderedAtoms.count + keys.count)
        for item in keys {
            let atomId = internAtom(item.name)
            if table.entries[atomId] == nil {
                table.orderedAtoms.append(atomId)
            }
            table.entries[atomId] = .group(attrs: item.attrs, group: group)
        }
        return group
    }

    /// Ensure the active realm's lazy TypedArrays / ArrayBuffer / DataView group is installed
    /// before host or JSI code directly allocates a `CH_CELL_ARRAY_BUFFER` or `CH_CELL_TYPED_ARRAY`.
    @inline(__always)
    func ensureTypedArraysInstalled() throws {
        if let g = activeRealmTypedArraysGroup, !g.installed {
            try runLazyGroupInstaller(g, targetObj: .object(globalObject))
        }
    }

    /// Execute a lazy builtin group installer with deterministic automatic `snapshotKey` tagging
    /// (`"<keyPrefix>#<localIndex>"`) and realm restoration.
    func runLazyGroupInstaller(_ group: LazyPropertyGroup, targetObj: JSValue) throws {
        guard !group.installed else { return }
        group.installed = true
        let prevGroup = activeLazyGroup
        let prevTargetIdx = activeLazyGroupTargetRootIdx
        let prevPrefix = activeLazyGroupKeyPrefix
        let prevFnIdx = activeLazyGroupFnIndex
        let prevRealm = activeRealmId
        let targetIdx = pushTempRoot(targetObj)
        if group.realmId != prevRealm && !realms.isEmpty && Int(group.realmId) < realms.count {
            switchActiveRealm(to: group.realmId)
        }
        activeLazyGroup = group
        activeLazyGroupTargetRootIdx = targetIdx
        activeLazyGroupKeyPrefix = group.keyPrefix
        activeLazyGroupFnIndex = 0
        if let prefix = group.keyPrefix { recordBuiltinInstall(prefix) }
        defer {
            cStateDirty = true
            activeLazyGroup = prevGroup
            activeLazyGroupTargetRootIdx = prevTargetIdx
            activeLazyGroupKeyPrefix = prevPrefix
            activeLazyGroupFnIndex = prevFnIdx
            if group.realmId != prevRealm && !realms.isEmpty && Int(prevRealm) < realms.count {
                switchActiveRealm(to: prevRealm)
            }
            popTempRoots(to: targetIdx)
        }
        do {
            try group.install(self, targetIdx)
        } catch {
            group.installed = false
            throw error
        }
    }

    // MARK: - Table Lookup & Attachment

    @inline(__always)
    func lazyPropertyTable(for objPtr: HeapPtr32, shapeId: UInt32) -> LazyPropertyTable? {
        guard shapes.hasLazyProps(shapeId), lazyPropsAtom != UInt32.max else { return nil }
        guard let slot = shapes.lookupSlot(shapeId: shapeId, atomId: lazyPropsAtom) else { return nil }
        let raw = heap.rawPtr(objPtr)
        let hdr = raw.load(as: ChCellHeader.self)
        let sv: UInt32
        if slot < hdr.aux {
            sv = raw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).load(as: UInt32.self)
        } else {
            let oc = raw.load(as: ChObjectCell.self)
            guard oc.overflow != 0 else { return nil }
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            sv = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + (Int(slot) - Int(hdr.aux)) * 4).load(as: UInt32.self)
        }
        let val = heap.unpackSmallValue(SmallValue(raw: sv))
        guard let idNum = val.asNumber else { return nil }
        let idx = Int(idNum)
        guard idx > 0 && idx < lazyPropertyTables.count else { return nil }
        return lazyPropertyTables[idx]
    }

    private func ensureLazyPropertyTableLocked(
        for objVal: JSValue,
        isHost: Bool,
        skipPicInvalidate: Bool = false
    ) throws -> LazyPropertyTable {
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else {
            throw VMError.runtimeError("defineLazyProperties requires an object target")
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT else {
            throw VMError.runtimeError("defineLazyProperties requires a plain JS object (CH_CELL_OBJECT)")
        }
        if let existing = lazyPropertyTable(for: ptr, shapeId: hdr.extra) {
            if isHost { existing.hasHostResolver = true }
            // Adding new lazy keys onto an existing object invalidates any absent/proto PICs.
            if !isBootstrappingBuiltins && !skipPicInvalidate {
                invalidatePICs()
            }
            return existing
        }

        let objIdx = pushTempRoot(objVal)
        defer { popTempRoots(to: objIdx) }

        let id: UInt32
        if let recycled = freeLazyPropertyIds.popLast() {
            id = recycled
        } else {
            id = UInt32(lazyPropertyTables.count)
            lazyPropertyTables.append(nil)
        }
        let curPtr = tempRoot(at: objIdx).asPtr!
        let table = LazyPropertyTable(owner: curPtr)
        table.hasHostResolver = isHost
        lazyPropertyTables[Int(id)] = table
        activeLazyTableCount += 1
        heap.hasActiveWeakRefs = true

        // Attach the internal `lazyPropsAtom` with `unique: true` so this lazy object's shape
        // never aliases a non-lazy object or another lazy object with different pending keys.
        let curRaw = heap.rawPtr(curPtr)
        let curHdr = curRaw.load(as: ChCellHeader.self)
        let (nextShape, slot) = shapes.transitionAdd(
            from: curHdr.extra,
            atomId: lazyPropsAtom,
            inlineCap: curHdr.aux,
            attrs: [],
            unique: true
        )
        let idVal = JSValue.number(Double(id))
        if slot < curHdr.aux {
            let sv = try heap.packSmallValue(idVal, roots: self)
            let movedPtr = tempRoot(at: objIdx).asPtr!
            let movedRaw = heap.rawPtr(movedPtr)
            movedRaw.advanced(by: MemoryLayout<ChObjectCell>.stride + Int(slot) * 4).storeBytes(of: sv.raw, as: UInt32.self)
            movedRaw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = nextShape
            table.owner = movedPtr
        } else {
            let ovfIdx = Int(slot) - Int(curHdr.aux)
            try ensureObjectOverflow(objIdx: objIdx, needed: ovfIdx + 1)
            let sv = try heap.packSmallValue(idVal, roots: self)
            let movedPtr = tempRoot(at: objIdx).asPtr!
            let movedRaw = heap.rawPtr(movedPtr)
            let oc = movedRaw.load(as: ChObjectCell.self)
            let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: oc.overflow))
            ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride + ovfIdx * 4).storeBytes(of: sv.raw, as: UInt32.self)
            let sa = ovfRaw.assumingMemoryBound(to: ChSmallValueArrayCell.self)
            if UInt32(ovfIdx + 1) > sa.pointee.len {
                sa.pointee.len = UInt32(ovfIdx + 1)
            }
            movedRaw.assumingMemoryBound(to: ChCellHeader.self).pointee.extra = nextShape
            table.owner = movedPtr
        }
        if !isBootstrappingBuiltins && !skipPicInvalidate {
            invalidatePICs()
        }
        return table
    }

    private func ensureObjectOverflow(objIdx: Int, needed: Int) throws {
        syncFromC()
        var ptr = tempRoot(at: objIdx).asPtr!
        var raw = heap.rawPtr(ptr)
        let objCell = raw.assumingMemoryBound(to: ChObjectCell.self)
        let ovfPtr = HeapPtr32(unchecked: objCell.pointee.overflow)
        if !ovfPtr.isNull && needed <= Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra) {
            return
        }
        let oldCap = ovfPtr.isNull ? 0 : Int(heap.rawPtr(ovfPtr).load(as: ChCellHeader.self).extra)
        let newCap = max(oldCap * 2, max(needed, 8))
        let newOvf = try heap.alloc(bytes: MemoryLayout<ChSmallValueArrayCell>.stride + newCap * 4, roots: self)
        ptr = tempRoot(at: objIdx).asPtr!
        raw = heap.rawPtr(ptr)
        let movedObj = raw.assumingMemoryBound(to: ChObjectCell.self)
        let prevOvf = HeapPtr32(unchecked: movedObj.pointee.overflow)
        let newSa = heap.rawPtr(newOvf).assumingMemoryBound(to: ChSmallValueArrayCell.self)
        newSa.pointee.header = ChCellHeader(
            kind: UInt8(CH_CELL_SV_ARRAY),
            flags: !heap.isInNursery(newOvf.raw) ? UInt8(CH_FLAG_OLD_GEN) : 0,
            aux: 0,
            extra: UInt32(newCap)
        )
        newSa.pointee.len = UInt32(needed)
        newSa.pointee.pad = 0
        let dstSlots = heap.rawPtr(newOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
        for i in 0..<newCap { dstSlots[i] = CH_SV_UNDEFINED }
        if !prevOvf.isNull {
            let prevLen = Int(heap.rawPtr(prevOvf).load(as: ChSmallValueArrayCell.self).len)
            memcpy(dstSlots, heap.rawPtr(prevOvf).advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride), prevLen * 4)
        }
        movedObj.pointee.overflow = newOvf.raw
        heap.writeBarrier(container: ptr.raw, stored: .object(newOvf))
        syncToC()
    }

    // MARK: - Runtime Property Resolution Hooks

    /// Check whether `atomId` is currently a pending (unmaterialized) lazy property on `objPtr`.
    /// Does NOT materialize the property.
    @inline(__always)
    func hasPendingLazyProperty(objPtr: HeapPtr32, shapeId: UInt32, atomId: UInt32) -> Bool {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              let entry = table.entries[atomId] else {
            return false
        }
        if !entry.isActive {
            table.entries.removeValue(forKey: atomId)
            return false
        }
        return true
    }

    /// Return the declared `PropAttrs` of a pending lazy property without materializing it.
    @inline(__always)
    func pendingLazyPropertyAttrs(objPtr: HeapPtr32, shapeId: UInt32, atomId: UInt32) -> PropAttrs? {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              let entry = table.entries[atomId] else {
            return nil
        }
        if !entry.isActive {
            table.entries.removeValue(forKey: atomId)
            return nil
        }
        return entry.attrs
    }

    /// If `atomId` is a pending lazy property on `objVal`, materialize it into a normal own
    /// property on `objVal` and return `true`. Returns `false` if `atomId` is not pending.
    /// Safe across GC: callers must re-read `objVal.asPtr` from a root after this returns `true`.
    @discardableResult
    func resolveLazyPropertyIfPresent(_ objVal: JSValue, atomId: UInt32) throws -> Bool {
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return false }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, shapes.hasLazyProps(hdr.extra) else { return false }
        guard let table = lazyPropertyTable(for: ptr, shapeId: hdr.extra),
              let entry = table.entries[atomId] else {
            return false
        }
        guard entry.isActive else {
            table.entries.removeValue(forKey: atomId)
            return false
        }

        let objIdx = pushTempRoot(objVal)
        defer { popTempRoots(to: objIdx) }

        // Remove before invoking callback to prevent re-entrant recursion.
        table.entries.removeValue(forKey: atomId)

        switch entry {
        case .single(let attrs, let resolver):
            do {
                let value = try resolver(self, tempRoot(at: objIdx), atomId)
                let valIdx = pushTempRoot(value)
                defer { popTempRoots(to: valIdx) }
                try defineOwnProperty(tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx), attrs: attrs)
                if let idx = table.orderedAtoms.firstIndex(of: atomId) {
                    table.orderedAtoms.remove(at: idx)
                }
                return true
            } catch {
                table.entries[atomId] = entry
                throw error
            }

        case .shared(let attrs, let resolverIndex):
            do {
                let resolver = table.sharedResolvers[resolverIndex]
                let value = try resolver(self, tempRoot(at: objIdx), atomId)
                let valIdx = pushTempRoot(value)
                defer { popTempRoots(to: valIdx) }
                try defineOwnProperty(tempRoot(at: objIdx), atomId: atomId, value: tempRoot(at: valIdx), attrs: attrs)
                if let idx = table.orderedAtoms.firstIndex(of: atomId) {
                    table.orderedAtoms.remove(at: idx)
                }
                return true
            } catch {
                table.entries[atomId] = entry
                throw error
            }

        case .group(_, let group):
            // Remove all sibling atoms belonging to this group from `table` before installing.
            var removedSiblings: [(UInt32, LazyPropertyKind)] = [(atomId, entry)]
            for (k, v) in table.entries {
                if case .group(_, let g) = v, g === group {
                    removedSiblings.append((k, v))
                }
            }
            for (k, _) in removedSiblings {
                table.entries.removeValue(forKey: k)
            }
            do {
                try runLazyGroupInstaller(group, targetObj: tempRoot(at: objIdx))
                return true
            } catch {
                for (k, v) in removedSiblings {
                    table.entries[k] = v
                }
                throw error
            }
        }
    }

    enum LazySetOutcome {
        case notFound
        case writable(PropAttrs)
        case readOnly
        /// Group property lacking `.writable` (may install an accessor with a setter, e.g.
        /// `Iterator.prototype.constructor`): materialize before assigning.
        case materializeFirst
    }

    /// Return the declared `PropAttrs` and whether a pending lazy property may be a group accessor.
    @inline(__always)
    func pendingLazyPropertyInfo(objPtr: HeapPtr32, shapeId: UInt32, atomId: UInt32) -> (attrs: PropAttrs, isGroup: Bool)? {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              let entry = table.entries[atomId] else {
            return nil
        }
        if !entry.isActive {
            table.entries.removeValue(forKey: atomId)
            return nil
        }
        let isGroup: Bool
        if case .group = entry { isGroup = true } else { isGroup = false }
        return (entry.attrs, isGroup)
    }

    /// Handle an assignment (`obj[atomId] = value`) targeting an unmaterialized lazy property.
    func consumePendingLazyPropertyForSet(
        objPtr: HeapPtr32,
        shapeId: UInt32,
        atomId: UInt32
    ) -> LazySetOutcome {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              let entry = table.entries[atomId] else {
            return .notFound
        }
        guard entry.isActive else {
            table.entries.removeValue(forKey: atomId)
            return .notFound
        }
        let attrs = entry.attrs
        if !attrs.contains(.writable) {
            if case .group = entry {
                return .materializeFirst
            }
            return .readOnly
        }
        table.entries.removeValue(forKey: atomId)
        if let idx = table.orderedAtoms.firstIndex(of: atomId) {
            table.orderedAtoms.remove(at: idx)
        }
        if case .group(_, let group) = entry {
            if isAnyRealmGlobalObject(objPtr) {
                group.suppressedGlobalAtoms.insert(atomId)
            } else {
                group.suppressedNonGlobalAtoms.insert(atomId)
            }
        }
        return .writable(attrs)
    }

    /// Handle `delete obj[atomId]` on an unmaterialized lazy property without materializing it.
    func deletePendingLazyProperty(
        objPtr: HeapPtr32,
        shapeId: UInt32,
        atomId: UInt32
    ) -> (found: Bool, deleted: Bool) {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              let entry = table.entries[atomId] else {
            return (false, false)
        }
        guard entry.isActive else {
            table.entries.removeValue(forKey: atomId)
            return (false, false)
        }
        if !entry.attrs.contains(.configurable) {
            return (true, false)
        }
        table.entries.removeValue(forKey: atomId)
        if let idx = table.orderedAtoms.firstIndex(of: atomId) {
            table.orderedAtoms.remove(at: idx)
        }
        if case .group(_, let group) = entry {
            if isAnyRealmGlobalObject(objPtr) {
                group.suppressedGlobalAtoms.insert(atomId)
            } else {
                group.suppressedNonGlobalAtoms.insert(atomId)
            }
        }
        return (true, true)
    }

    /// Return all active pending lazy atom IDs on `objPtr` in registration order without
    /// materializing their values.
    func pendingLazyAtoms(
        objPtr: HeapPtr32,
        shapeId: UInt32,
        onlyEnumerable: Bool
    ) -> [UInt32] {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              !table.entries.isEmpty else {
            return []
        }
        var out: [UInt32] = []
        out.reserveCapacity(table.entries.count)
        for atomId in table.orderedAtoms {
            guard let entry = table.entries[atomId] else { continue }
            if !entry.isActive {
                table.entries.removeValue(forKey: atomId)
                continue
            }
            if onlyEnumerable && !entry.attrs.contains(.enumerable) { continue }
            if shapes.lookupSlot(shapeId: shapeId, atomId: atomId) != nil { continue }
            out.append(atomId)
        }
        return out
    }

    /// Check if pending lazy properties satisfy `Object.isSealed` (`checkWritable == false`) or
    /// `Object.isFrozen` (`checkWritable == true`) without materializing them.
    func pendingLazySatisfiesIntegrity(
        objPtr: HeapPtr32,
        shapeId: UInt32,
        checkWritable: Bool
    ) -> Bool {
        guard let table = lazyPropertyTable(for: objPtr, shapeId: shapeId),
              !table.entries.isEmpty else {
            return true
        }
        for (_, entry) in table.entries {
            if !entry.isActive { continue }
            if entry.attrs.contains(.configurable) { return false }
            if checkWritable && entry.attrs.contains(.writable) { return false }
        }
        return true
    }

    /// Materialize every pending lazy property on `objVal` (for `preventExtensions`, `seal`,
    /// `freeze`, or snapshot capture).
    @_spi(ChamoisInternal)
    public func materializeAllLazyProperties(_ objVal: JSValue) throws {
        guard objVal.isObject, let ptr = objVal.asPtr, !ptr.isNull else { return }
        let hdr = heap.rawPtr(ptr).load(as: ChCellHeader.self)
        guard UInt32(hdr.kind) == CH_CELL_OBJECT, shapes.hasLazyProps(hdr.extra) else { return }
        let objIdx = pushTempRoot(objVal)
        defer { popTempRoots(to: objIdx) }

        // Loop in registration order until no active entries remain.
        while true {
            guard let curPtr = tempRoot(at: objIdx).asPtr, !curPtr.isNull else { break }
            let curHdr = heap.rawPtr(curPtr).load(as: ChCellHeader.self)
            guard let table = lazyPropertyTable(for: curPtr, shapeId: curHdr.extra) else { break }
            var nextAtom: UInt32? = nil
            for atomId in table.orderedAtoms {
                guard let entry = table.entries[atomId] else { continue }
                if !entry.isActive {
                    table.entries.removeValue(forKey: atomId)
                    continue
                }
                nextAtom = atomId
                break
            }
            guard let atomId = nextAtom else { break }
            _ = try resolveLazyPropertyIfPresent(tempRoot(at: objIdx), atomId: atomId)
        }
    }

    /// Materialize all remaining lazy built-ins across all realms in canonical order (used before
    /// writing `.chsnap` v1 disk snapshots and when building `BuiltinNativeTable.shared`).
    func materializeAllLazyBuiltins() throws {
        if realms.isEmpty {
            try materializeAllLazyBuiltinsInActiveRealm()
            return
        }
        let savedRealm = activeRealmId
        for rIdx in 0..<realms.count {
            switchActiveRealm(to: UInt32(rIdx))
            try materializeAllLazyBuiltinsInActiveRealm()
        }
        switchActiveRealm(to: savedRealm)
    }

    func materializeAllLazyBuiltinsInActiveRealm() throws {
        try materializeAllLazyProperties(.object(globalObject))
        // Also materialize any lazy constructors on `Intl` (if `Intl` was created with lazy members).
        let intlVal = getProperty(.object(globalObject), atomId: internAtom("Intl"))
        if intlVal.isObject {
            try materializeAllLazyProperties(intlVal)
        }
        if !bigintProto.isNull {
            try materializeAllLazyProperties(.object(bigintProto))
        }
        if !iteratorProto.isNull {
            try materializeAllLazyProperties(.object(iteratorProto))
        }
    }

    /// Returns `true` if any live `LazyPropertyTable` holds a non-serializable host/JSI resolver.
    func hasUnserializableLazyHostTables() -> Bool {
        for table in lazyPropertyTables {
            if let table, table.hasHostResolver, !table.entries.isEmpty {
                return true
            }
        }
        return false
    }

    /// Update weak owner pointers of all live `LazyPropertyTable`s after GC and release dead ones.
    func updateLazyPropertyWeakRefs(resolveInfo: UnsafePointer<ChGcResolveInfo>) {
        guard activeLazyTableCount > 0 else { return }
        for i in 1..<lazyPropertyTables.count {
            guard let table = lazyPropertyTables[i] else { continue }
            let newOff = ch_gc_resolve_alive(resolveInfo, table.owner.raw)
            if newOff != 0 {
                table.owner = HeapPtr32(unchecked: newOff)
            } else {
                table.releaseAll()
                lazyPropertyTables[i] = nil
                freeLazyPropertyIds.append(UInt32(i))
                activeLazyTableCount -= 1
            }
        }
    }
}
