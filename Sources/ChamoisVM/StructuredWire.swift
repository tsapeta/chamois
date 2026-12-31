import CChamoisABI
import ChamoisCore
import Foundation

// MARK: - Cross-VM Structured Clone Wire Format

/// An immutable, `Sendable` representation of a JavaScript value graph produced by the HTML
/// Structured Clone algorithm for cross-VM transfer (`Worker`, `MessagePort`, `BroadcastChannel`,
/// and `node:worker_threads`).
///
/// Supports primitives (`undefined`, `null`, `boolean`, `number` preserving `-0`/`NaN`, `string`,
/// `bigint`), circular/shared object graphs, plain objects, arrays (dense, double, sparse),
/// `Date`, `RegExp`, `Map`, `Set`, `Error` (with `cause`/`stack`), `ArrayBuffer` (copied or
/// transferred and detached in sender), zero-copy `SharedArrayBuffer` (`ExternalBufferBox`),
/// `TypedArray`, `DataView`, `Blob`, `File`, `DOMException`, and transferred `MessagePort` handles.
public struct JSStructuredWireValue: @unchecked Sendable {
    enum Node: @unchecked Sendable {
        case undefined
        case null
        case bool(Bool)
        case number(UInt64) // IEEE-754 bitPattern (preserves -0 and NaN)
        case string(String)
        case bigInt(String) // base-10 signed decimal string
        case array(length: UInt32, sparse: Bool, elements: [(UInt32, Int)])
        case packedDoubleArray([Double])
        case object(nullProto: Bool, entries: [(String, Int)])
        case date(Double)
        case regExp(source: String, flags: String)
        case map([(Int, Int)])
        case set([Int])
        case error(name: String, message: String, hasMessage: Bool, stack: String?, cause: Int?)
        case arrayBuffer([UInt8])
        case sharedArrayBuffer(ExternalBufferBox)
        case typedArray(kind: UInt16, bufferNode: Int, byteOffset: UInt32, length: UInt32, flags: UInt8)
        case dataView(bufferNode: Int, byteOffset: UInt32, byteLength: UInt32, flags: UInt8)
        case messagePort(Int64)
        /// A `Blob`, `File`, or `DOMException` with the fields of its state
        case webObject(className: String, fields: [(String, Int)])
    }

    let rootIndex: Int
    let nodes: [Node]

    public static let undefined = JSStructuredWireValue(rootIndex: 0, nodes: [.undefined])

    /// Serialize `value` from `vm` into a `Sendable` wire graph, validating and applying any
    /// `transferList` (`ArrayBuffer`s to detach, `MessagePort`s to move).
    public static func serialize(
        _ value: JSValue,
        from vm: JSVM,
        transferList: JSValue? = nil
    ) throws -> JSStructuredWireValue {
        try vm.withBoundary {
            try serializeLocked(value, from: vm, transferList: transferList)
        }
    }

    /// Deserialize this wire graph into `vm`, re-attaching shared `SharedArrayBuffer` backing stores
    /// zero-copy and binding transferred `MessagePort` endpoints to `vm`.
    public func deserialize(into vm: JSVM) throws -> JSValue {
        try vm.withBoundary {
            try deserializeLocked(into: vm)
        }
    }

    private static func serializeLocked(
        _ value: JSValue,
        from vm: JSVM,
        transferList: JSValue?
    ) throws -> JSStructuredWireValue {
        let topMark = vm.pushTempRoot(value)
        let transIdx = transferList.map { vm.pushTempRoot($0) }
        defer { vm.popTempRoots(to: topMark) }

        let portIdAtom = vm.internAtom("__ch_portId")
        let untransferableAtom = vm.internAtom("__ch_untransferable")

        // 1. Validate optional transfer list (ArrayBuffers and MessagePorts)
        var transferABRoots: [HostRoot] = []
        var transferPortRoots: [(root: HostRoot, portId: Int64)] = []
        defer {
            for r in transferABRoots { vm.unpinRoot(r) }
            for p in transferPortRoots { vm.unpinRoot(p.root) }
        }

        if let transIdx {
            let tVal = vm.tempRoot(at: transIdx)
            if !tVal.isUndefined && !tVal.isNull {
                guard tVal.isObject else {
                    throw VMError.jsException("TypeError: transferList must be an array or iterable")
                }
                let lenVal = try vm.getPropertyThrowing(vm.tempRoot(at: transIdx), atomId: vm.internAtom("length"))
                let len = Int(max(0.0, try vm.toNumberThrowing(lenVal)))
                for i in 0..<len {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: transIdx), atomId: vm.internAtom(String(i)))
                    let eIdx = vm.pushTempRoot(elem)
                    vm.syncFromC()
                    let curElem = vm.tempRoot(at: eIdx)
                    guard curElem.isObject, let ep = curElem.asPtr, !ep.isNull else {
                        vm.popTempRoots(to: eIdx)
                        throw VMError.jsException("DataCloneError: Transfer list item is not transferable")
                    }
                    let utVal = vm.getProperty(curElem, atomId: untransferableAtom)
                    if vm.isTruthy(utVal) {
                        vm.popTempRoots(to: eIdx)
                        throw VMError.jsException("DataCloneError: Object marked as untransferable cannot be transferred")
                    }
                    let hdr = vm.heap.rawPtr(ep).load(as: ChCellHeader.self)
                    if UInt32(hdr.kind) == CH_CELL_ARRAY_BUFFER {
                        let ab = vm.heap.rawPtr(ep).load(as: ChArrayBufferCell.self)
                        if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                            vm.popTempRoots(to: eIdx)
                            throw VMError.jsException("DataCloneError: Cannot transfer a detached ArrayBuffer")
                        }
                        if (ab.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0 {
                            vm.popTempRoots(to: eIdx)
                            throw VMError.jsException("DataCloneError: SharedArrayBuffer cannot be transferred")
                        }
                        if transferABRoots.contains(where: { vm.getRoot($0).raw == curElem.raw }) {
                            vm.popTempRoots(to: eIdx)
                            throw VMError.jsException("DataCloneError: Duplicate ArrayBuffer in transfer list")
                        }
                        transferABRoots.append(vm.pinRoot(curElem))
                    } else if UInt32(hdr.kind) == CH_CELL_OBJECT {
                        let pidVal = vm.getProperty(curElem, atomId: portIdAtom)
                        guard let pidNum = pidVal.asNumber, pidNum.isFinite, pidNum > 0 else {
                            vm.popTempRoots(to: eIdx)
                            throw VMError.jsException("DataCloneError: Transfer list item is not transferable")
                        }
                        let pid = Int64(pidNum)
                        if transferPortRoots.contains(where: { $0.portId == pid }) {
                            vm.popTempRoots(to: eIdx)
                            throw VMError.jsException("DataCloneError: Duplicate MessagePort in transfer list")
                        }
                        transferPortRoots.append((vm.pinRoot(curElem), pid))
                    } else {
                        vm.popTempRoots(to: eIdx)
                        throw VMError.jsException("DataCloneError: Transfer list item is not transferable")
                    }
                    vm.popTempRoots(to: eIdx)
                }
            }
        }

        // 2. Walk value graph with GC-safe memoization (pinned HostRoots + epoch-validated raw index)
        var nodes: [Node] = []
        var memoPairs: [(src: HostRoot, nodeIdx: Int)] = []
        var rawIndex: [UInt32: Int] = [:]
        var cachedGCs: Int = vm.heap.minorGCs &+ vm.heap.majorGCs
        defer {
            for p in memoPairs { vm.unpinRoot(p.src) }
        }

        func refreshIndexIfNeeded() {
            let curGCs = vm.heap.minorGCs &+ vm.heap.majorGCs
            if curGCs != cachedGCs {
                rawIndex.removeAll(keepingCapacity: true)
                for p in memoPairs {
                    if let sp = vm.getRoot(p.src).asPtr {
                        rawIndex[sp.raw] = p.nodeIdx
                    }
                }
                cachedGCs = curGCs
            }
        }

        func lookupMemo(_ ptr: HeapPtr32) -> Int? {
            refreshIndexIfNeeded()
            return rawIndex[ptr.raw]
        }

        func reserveNode(for srcVal: JSValue) -> Int {
            refreshIndexIfNeeded()
            let idx = nodes.count
            nodes.append(.undefined)
            memoPairs.append((vm.pinRoot(srcVal), idx))
            if let sp = srcVal.asPtr {
                rawIndex[sp.raw] = idx
            }
            return idx
        }

        let dateAtom = vm.internAtom(JSVM.dateValueAtomName)
        let reSrcAtom = vm.internAtom(JSVM.reSourceAtomName)
        let reFlgAtom = vm.internAtom(JSVM.reFlagsAtomName)
        let errDataAtom = vm.internAtom(JSVM.errorDataAtomName)
        var transferredPortsSeen: Set<Int64> = []

        func encode(_ cur: JSValue, depth: Int) throws -> Int {
            guard depth < 256 else {
                throw VMError.jsException("RangeError: Maximum structuredClone call depth exceeded")
            }
            if cur.isUndefined {
                nodes.append(.undefined)
                return nodes.count - 1
            }
            if cur.isNull {
                nodes.append(.null)
                return nodes.count - 1
            }
            if cur.isBool {
                nodes.append(.bool(cur.asBool ?? false))
                return nodes.count - 1
            }
            if cur.isNumber, let n = cur.asNumber {
                nodes.append(.number(n.bitPattern))
                return nodes.count - 1
            }
            if !cur.isHeapPtr {
                if cur.isHostCap {
                    throw VMError.jsException("DataCloneError: Host handle cannot be cloned")
                }
                nodes.append(.undefined)
                return nodes.count - 1
            }
            if cur.isString {
                nodes.append(.string(vm.readString(cur) ?? ""))
                return nodes.count - 1
            }
            if cur.isCell {
                if vm.isSymbolValue(cur) {
                    throw VMError.jsException("DataCloneError: Symbol could not be cloned")
                }
                if vm.isBigIntValue(cur) {
                    nodes.append(.bigInt(vm.bigIntToString(cur, radix: 10)))
                    return nodes.count - 1
                }
                throw VMError.jsException("DataCloneError: Value could not be cloned")
            }
            if cur.isClosure {
                throw VMError.jsException("DataCloneError: Function could not be cloned")
            }
            guard cur.isObject, let ptr = cur.asPtr, !ptr.isNull else {
                throw VMError.jsException("DataCloneError: Value could not be cloned")
            }

            if let existing = lookupMemo(ptr) {
                return existing
            }

            let srcMark = vm.pushTempRoot(cur)
            defer { vm.popTempRoots(to: srcMark) }

            vm.syncFromC()
            let curPtr = vm.tempRoot(at: srcMark).asPtr!
            let hdr = vm.heap.rawPtr(curPtr).load(as: ChCellHeader.self)
            switch UInt32(hdr.kind) {
            case CH_CELL_NATIVE_FN, CH_CELL_ACCESSOR, CH_CELL_HOST_OBJECT, CH_CELL_JSI_HOST_OBJ:
                throw VMError.jsException("DataCloneError: Object could not be cloned")

            case CH_CELL_ARRAY_BUFFER:
                let ab = vm.heap.rawPtr(curPtr).load(as: ChArrayBufferCell.self)
                if (ab.header.flags & UInt8(CH_FLAG_DETACHED)) != 0 {
                    throw VMError.jsException("DataCloneError: ArrayBuffer is detached")
                }
                let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                if (ab.header.aux & UInt16(CH_AB_AUX_SHARED)) != 0 {
                    guard let box = vm.extractSharedBufferBox(vm.tempRoot(at: srcMark)) else {
                        throw VMError.jsException("DataCloneError: SharedArrayBuffer backing store unavailable")
                    }
                    nodes[nodeIdx] = .sharedArrayBuffer(box)
                    return nodeIdx
                }
                let byteLen = Int(ab.header.extra)
                var copiedBytes: [UInt8] = []
                if byteLen > 0, let data = ab.data {
                    copiedBytes = Array(UnsafeBufferPointer<UInt8>(start: data, count: byteLen))
                }
                nodes[nodeIdx] = .arrayBuffer(copiedBytes)
                return nodeIdx

            case CH_CELL_TYPED_ARRAY:
                let ta = vm.heap.rawPtr(curPtr).load(as: ChTypedArrayCell.self)
                guard ta.buffer != 0 else {
                    throw VMError.jsException("DataCloneError: TypedArray has a detached ArrayBuffer")
                }
                let srcABVal = JSValue.object(HeapPtr32(unchecked: ta.buffer))
                let kind = ta.header.aux
                let byteOff = ta.byteOffset
                let length = ta.header.extra
                let flags = ta.header.flags & ~UInt8(CH_FLAG_OLD_GEN)
                let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                let bufNode = try encode(srcABVal, depth: depth + 1)
                nodes[nodeIdx] = .typedArray(kind: kind, bufferNode: bufNode, byteOffset: byteOff, length: length, flags: flags)
                return nodeIdx

            case CH_CELL_DATA_VIEW:
                let dv = vm.heap.rawPtr(curPtr).load(as: ChDataViewCell.self)
                guard dv.buffer != 0 else {
                    throw VMError.jsException("DataCloneError: DataView has a detached ArrayBuffer")
                }
                let srcABVal = JSValue.object(HeapPtr32(unchecked: dv.buffer))
                let byteOff = dv.byteOffset
                let byteLen = dv.header.extra
                let flags = dv.header.flags & ~UInt8(CH_FLAG_OLD_GEN)
                let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                let bufNode = try encode(srcABVal, depth: depth + 1)
                nodes[nodeIdx] = .dataView(bufferNode: bufNode, byteOffset: byteOff, byteLength: byteLen, flags: flags)
                return nodeIdx

            case CH_CELL_ARRAY:
                let ac = vm.heap.rawPtr(curPtr).load(as: ChArrayCell.self)
                let len = ac.header.extra
                let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                if ac.storage == 0 && len > 0 {
                    nodes[nodeIdx] = .array(length: len, sparse: true, elements: [])
                    return nodeIdx
                }
                if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) && ac.storage != 0 {
                    let st = HeapPtr32(unchecked: ac.storage)
                    let da = vm.heap.rawPtr(st).load(as: ChDoubleArrayCell.self)
                    let copyCount = min(Int(len), Int(da.len))
                    var doubles = [Double](repeating: 0, count: copyCount)
                    if copyCount > 0 {
                        let base = vm.heap.rawPtr(st).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                        for i in 0..<copyCount { doubles[i] = base[i] }
                    }
                    nodes[nodeIdx] = .packedDoubleArray(doubles)
                    return nodeIdx
                }
                var elems: [(UInt32, Int)] = []
                elems.reserveCapacity(Int(len))
                for i in 0..<Int(len) {
                    let elem = try vm.getPropertyThrowing(vm.tempRoot(at: srcMark), atomId: vm.internAtom(String(i)))
                    let childIdx = try encode(elem, depth: depth + 1)
                    elems.append((UInt32(i), childIdx))
                }
                nodes[nodeIdx] = .array(length: len, sparse: false, elements: elems)
                return nodeIdx

            case CH_CELL_OBJECT:
                // 0. MessagePort (must appear in transferList)
                let maybePortVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: portIdAtom)
                if let pidNum = maybePortVal.asNumber, pidNum.isFinite, pidNum > 0 {
                    let pid = Int64(pidNum)
                    guard transferPortRoots.contains(where: { $0.portId == pid }) else {
                        throw VMError.jsException("DataCloneError: MessagePort must be included in transferList to be transferred")
                    }
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    transferredPortsSeen.insert(pid)
                    nodes[nodeIdx] = .messagePort(pid)
                    return nodeIdx
                }
                if let (className, stateValue) = try vm.webStateToClone(vm.tempRoot(at: srcMark)) {
                    let state = vm.pushTempRoot(stateValue)
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    let fields = try vm.webStateFields(stateValue).map { atom in
                        (vm.atomName(atom), try encode(vm.getProperty(vm.tempRoot(at: state), atomId: atom), depth: depth + 1))
                    }
                    nodes[nodeIdx] = .webObject(className: className, fields: fields)
                    return nodeIdx
                }

                // 1. Date
                if vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: dateAtom) != nil {
                    let ms = vm.getProperty(vm.tempRoot(at: srcMark), atomId: dateAtom).asNumber ?? .nan
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    nodes[nodeIdx] = .date(ms)
                    return nodeIdx
                }
                // 2. RegExp
                if vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: reSrcAtom) != nil {
                    let sVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: reSrcAtom)
                    let fVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: reFlgAtom)
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    nodes[nodeIdx] = .regExp(source: vm.readString(sVal) ?? "", flags: vm.readString(fVal) ?? "")
                    return nodeIdx
                }
                // 3. Map
                if let cid = vm.collectionIdOf(vm.tempRoot(at: srcMark)), let backing = vm.mapBacking(cid) {
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    var entryRoots: [(HostRoot, HostRoot)] = []
                    defer {
                        for (kr, vr) in entryRoots { vm.unpinRoot(kr); vm.unpinRoot(vr) }
                    }
                    for e in backing.entries where e.alive {
                        entryRoots.append((vm.pinRoot(e.key), vm.pinRoot(e.value)))
                    }
                    var pairs: [(Int, Int)] = []
                    pairs.reserveCapacity(entryRoots.count)
                    for (kr, vr) in entryRoots {
                        let kIdx = try encode(vm.getRoot(kr), depth: depth + 1)
                        let vIdx = try encode(vm.getRoot(vr), depth: depth + 1)
                        pairs.append((kIdx, vIdx))
                    }
                    nodes[nodeIdx] = .map(pairs)
                    return nodeIdx
                }
                // 4. Set
                if let cid = vm.collectionIdOf(vm.tempRoot(at: srcMark)), let backing = vm.setBacking(cid) {
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    var itemRoots: [HostRoot] = []
                    defer { for r in itemRoots { vm.unpinRoot(r) } }
                    for e in backing.entries where e.alive {
                        itemRoots.append(vm.pinRoot(e.value))
                    }
                    var items: [Int] = []
                    items.reserveCapacity(itemRoots.count)
                    for r in itemRoots {
                        items.append(try encode(vm.getRoot(r), depth: depth + 1))
                    }
                    nodes[nodeIdx] = .set(items)
                    return nodeIdx
                }
                // 5. Error
                if vm.shapes.lookupSlot(shapeId: hdr.extra, atomId: errDataAtom) != nil {
                    let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                    let nameVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: vm.internAtom("name"))
                    let msgVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: vm.internAtom("message"))
                    let stackVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: vm.internAtom("stack"))
                    let causeVal = vm.getProperty(vm.tempRoot(at: srcMark), atomId: vm.internAtom("cause"))
                    let errName = (nameVal.isString ? vm.readString(nameVal) : nil) ?? "Error"
                    let errMsg = (msgVal.isString ? vm.readString(msgVal) : nil) ?? ""
                    let stackStr = stackVal.isString ? vm.readString(stackVal) : nil
                    let causeIdx: Int? = causeVal.isUndefined ? nil : (try encode(causeVal, depth: depth + 1))
                    nodes[nodeIdx] = .error(name: errName, message: errMsg, hasMessage: !msgVal.isUndefined, stack: stackStr, cause: causeIdx)
                    return nodeIdx
                }

                // 6. Plain object (own enumerable string properties)
                if vm.shapes.hasLazyProps(hdr.extra) {
                    try vm.materializeAllLazyProperties(vm.tempRoot(at: srcMark))
                }
                vm.syncFromC()
                let curObjPtr = vm.tempRoot(at: srcMark).asPtr!
                let curObj = vm.heap.rawPtr(curObjPtr).load(as: ChObjectCell.self)
                let nullProto = curObj.proto == 0
                let ordered = vm.shapes.orderedEntries(of: curObj.header.extra, enumerableOnly: true)
                let nodeIdx = reserveNode(for: vm.tempRoot(at: srcMark))
                var entries: [(String, Int)] = []
                entries.reserveCapacity(ordered.count)
                for (atomId, _) in ordered {
                    let key = vm.atomName(atomId)
                    if key.hasPrefix(JSVM.symPrefix) || key.hasPrefix(JSVM.privPrefix) || key.hasPrefix(JSVM.internalPrefix) {
                        continue
                    }
                    let propVal = try vm.getPropertyThrowing(vm.tempRoot(at: srcMark), atomId: atomId)
                    let valIdx = try encode(propVal, depth: depth + 1)
                    entries.append((key, valIdx))
                }
                nodes[nodeIdx] = .object(nullProto: nullProto, entries: entries)
                return nodeIdx

            default:
                throw VMError.jsException("DataCloneError: Value could not be cloned")
            }
        }

        let rootIdx = try encode(vm.tempRoot(at: topMark), depth: 0)

        // 3. Apply transfers atomically ONLY after the whole graph serialized without error!
        for tr in transferABRoots {
            vm.detachArrayBuffer(vm.getRoot(tr))
        }
        for tp in transferPortRoots {
            let portObj = vm.getRoot(tp.root)
            let pMark = vm.pushTempRoot(portObj)
            // Neuter sender's JS MessagePort wrapper and detach native endpoint from sender VM.
            try vm.setProperty(vm.tempRoot(at: pMark), atomId: portIdAtom, value: .number(0))
            vm.popTempRoots(to: pMark)
            JSMessagePortRegistry.shared.detachForTransfer(portId: tp.portId, ownerVM: vm)
            if !transferredPortsSeen.contains(tp.portId) {
                // Port was in transferList but not referenced by the message graph -> close cleanly.
                JSMessagePortRegistry.shared.close(portId: tp.portId, ownerVM: vm)
            }
        }

        return JSStructuredWireValue(rootIndex: rootIdx, nodes: nodes)
    }

    private func deserializeLocked(into vm: JSVM) throws -> JSValue {
        guard rootIndex >= 0 && rootIndex < nodes.count else { return .undefined }

        var materialized = [HostRoot?](repeating: nil, count: nodes.count)
        defer {
            for r in materialized {
                if let r { vm.unpinRoot(r) }
            }
        }

        let mapCtorRoot = vm.pinRoot(vm.getGlobal("Map"))
        let setCtorRoot = vm.pinRoot(vm.getGlobal("Set"))
        defer {
            vm.unpinRoot(mapCtorRoot)
            vm.unpinRoot(setCtorRoot)
        }

        func decode(_ idx: Int) throws -> JSValue {
            if let existing = materialized[idx] {
                return vm.getRoot(existing)
            }
            switch nodes[idx] {
            case .undefined:
                return .undefined
            case .null:
                return .null
            case .bool(let b):
                return .bool(b)
            case .number(let bits):
                return .number(Double(bitPattern: bits))
            case .string(let s):
                return try vm.allocString(s)
            case .bigInt(let dec):
                return try vm.parseBigIntFromString(dec)

            case .arrayBuffer(let bytes):
                let ab = try bytes.withUnsafeBufferPointer { buf in
                    try vm.allocArrayBuffer(copying: buf)
                }
                materialized[idx] = vm.pinRoot(ab)
                return vm.getRoot(materialized[idx]!)

            case .sharedArrayBuffer(let box):
                let sab = try vm.wrapSharedBufferBox(box)
                materialized[idx] = vm.pinRoot(sab)
                return vm.getRoot(materialized[idx]!)

            case .typedArray(let kind, let bufNode, let byteOffset, let length, let flags):
                let abVal = try decode(bufNode)
                let abIdx = vm.pushTempRoot(abVal)
                defer { vm.popTempRoots(to: abIdx) }
                vm.syncFromC()
                let newTaPtr = try vm.heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: vm)
                vm.syncToC()
                let movedAB = vm.tempRoot(at: abIdx).asPtr!
                let isOld = !vm.heap.isInNursery(newTaPtr.raw)
                let newTa = vm.heap.rawPtr(newTaPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
                let cleanFlags = (flags & ~UInt8(CH_FLAG_OLD_GEN)) | (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0)
                newTa.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_TYPED_ARRAY),
                    flags: cleanFlags,
                    aux: kind,
                    extra: length
                )
                newTa.pointee.buffer = movedAB.raw
                newTa.pointee.byteOffset = byteOffset
                vm.heap.writeBarrier(container: newTaPtr.raw, stored: .object(movedAB))
                let res = JSValue.object(newTaPtr)
                materialized[idx] = vm.pinRoot(res)
                return vm.getRoot(materialized[idx]!)

            case .dataView(let bufNode, let byteOffset, let byteLength, let flags):
                let abVal = try decode(bufNode)
                let abIdx = vm.pushTempRoot(abVal)
                defer { vm.popTempRoots(to: abIdx) }
                vm.syncFromC()
                let newDvPtr = try vm.heap.alloc(bytes: MemoryLayout<ChDataViewCell>.stride, roots: vm)
                vm.syncToC()
                let movedAB = vm.tempRoot(at: abIdx).asPtr!
                let isOld = !vm.heap.isInNursery(newDvPtr.raw)
                let newDv = vm.heap.rawPtr(newDvPtr).assumingMemoryBound(to: ChDataViewCell.self)
                let cleanFlags = (flags & ~UInt8(CH_FLAG_OLD_GEN)) | (isOld ? UInt8(CH_FLAG_OLD_GEN) : 0)
                newDv.pointee.header = ChCellHeader(
                    kind: UInt8(CH_CELL_DATA_VIEW),
                    flags: cleanFlags,
                    aux: 0,
                    extra: byteLength
                )
                newDv.pointee.buffer = movedAB.raw
                newDv.pointee.byteOffset = byteOffset
                vm.heap.writeBarrier(container: newDvPtr.raw, stored: .object(movedAB))
                let res = JSValue.object(newDvPtr)
                materialized[idx] = vm.pinRoot(res)
                return vm.getRoot(materialized[idx]!)

            case .packedDoubleArray(let doubles):
                let dstArr = try vm.allocArray(capacity: Swift.max(doubles.count, 4), elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                vm.syncFromC()
                if !doubles.isEmpty, let dstPtr = dstArr.asPtr {
                    let dstAc = vm.heap.rawPtr(dstPtr).assumingMemoryBound(to: ChArrayCell.self)
                    let dstSt = HeapPtr32(unchecked: dstAc.pointee.storage)
                    let dstDa = vm.heap.rawPtr(dstSt).assumingMemoryBound(to: ChDoubleArrayCell.self)
                    let base = vm.heap.rawPtr(dstSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride).assumingMemoryBound(to: Double.self)
                    for i in 0..<doubles.count { base[i] = doubles[i] }
                    dstDa.pointee.len = UInt32(doubles.count)
                    dstAc.pointee.header.extra = UInt32(doubles.count)
                }
                materialized[idx] = vm.pinRoot(dstArr)
                return vm.getRoot(materialized[idx]!)

            case .array(let length, let sparse, let elements):
                if sparse {
                    let sp = try vm.allocSparseArray(length: length)
                    materialized[idx] = vm.pinRoot(sp)
                    return vm.getRoot(materialized[idx]!)
                }
                let dstArr = try vm.allocArray(capacity: Swift.max(Int(length), 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
                let root = vm.pinRoot(dstArr)
                materialized[idx] = root
                for (_, childIdx) in elements {
                    let val = try decode(childIdx)
                    let vMark = vm.pushTempRoot(val)
                    try vm.arrayPush(arrayVal: vm.getRoot(root), element: vm.tempRoot(at: vMark))
                    vm.popTempRoots(to: vMark)
                }
                return vm.getRoot(root)

            case .object(let nullProto, let entries):
                let dstPtr = try vm.allocObjectCell(inlineCap: UInt16(Swift.max(entries.count, 4)), proto: nullProto ? .null : nil)
                let root = vm.pinRoot(.object(dstPtr))
                materialized[idx] = root
                for (key, valIdx) in entries {
                    let val = try decode(valIdx)
                    let vMark = vm.pushTempRoot(val)
                    try vm.setProperty(vm.getRoot(root), atomId: vm.internAtom(key), value: vm.tempRoot(at: vMark))
                    vm.popTempRoots(to: vMark)
                }
                return vm.getRoot(root)

            case .date(let ms):
                let dateCtor = vm.getGlobal("Date")
                let argsArr: [JSValue] = [.number(ms)]
                let cloned = try argsArr.withUnsafeBufferPointer { try vm.constructValue(dateCtor, args: $0) }
                materialized[idx] = vm.pinRoot(cloned)
                return vm.getRoot(materialized[idx]!)

            case .regExp(let source, let flags):
                let sVal = try vm.allocString(source)
                let sMark = vm.pushTempRoot(sVal)
                let fVal = try vm.allocString(flags)
                let fMark = vm.pushTempRoot(fVal)
                defer { vm.popTempRoots(to: sMark) }
                let reCtor = vm.getGlobal("RegExp")
                let argsArr: [JSValue] = [vm.tempRoot(at: sMark), vm.tempRoot(at: fMark)]
                let cloned = try argsArr.withUnsafeBufferPointer { try vm.constructValue(reCtor, args: $0) }
                materialized[idx] = vm.pinRoot(cloned)
                return vm.getRoot(materialized[idx]!)

            case .map(let pairs):
                let emptyArgs: [JSValue] = []
                let dstMap = try emptyArgs.withUnsafeBufferPointer { try vm.constructValue(vm.getRoot(mapCtorRoot), args: $0) }
                let root = vm.pinRoot(dstMap)
                materialized[idx] = root
                let setMethod = vm.getProperty(vm.getRoot(root), atomId: vm.internAtom("set"))
                let setIdx = vm.pushTempRoot(setMethod)
                defer { vm.popTempRoots(to: setIdx) }
                for (kIdx, vIdx) in pairs {
                    let kVal = try decode(kIdx)
                    let km = vm.pushTempRoot(kVal)
                    let vVal = try decode(vIdx)
                    let vmIdx = vm.pushTempRoot(vVal)
                    _ = try vm.call(vm.tempRoot(at: setIdx), thisVal: vm.getRoot(root), args: [vm.tempRoot(at: km), vm.tempRoot(at: vmIdx)])
                    vm.popTempRoots(to: km)
                }
                return vm.getRoot(root)

            case .set(let items):
                let emptyArgs: [JSValue] = []
                let dstSet = try emptyArgs.withUnsafeBufferPointer { try vm.constructValue(vm.getRoot(setCtorRoot), args: $0) }
                let root = vm.pinRoot(dstSet)
                materialized[idx] = root
                let addMethod = vm.getProperty(vm.getRoot(root), atomId: vm.internAtom("add"))
                let addIdx = vm.pushTempRoot(addMethod)
                defer { vm.popTempRoots(to: addIdx) }
                for itemIdx in items {
                    let vVal = try decode(itemIdx)
                    let vmIdx = vm.pushTempRoot(vVal)
                    _ = try vm.call(vm.tempRoot(at: addIdx), thisVal: vm.getRoot(root), args: [vm.tempRoot(at: vmIdx)])
                    vm.popTempRoots(to: vmIdx)
                }
                return vm.getRoot(root)

            case .error(let name, let message, let hasMessage, let stack, let cause):
                let errVal = try vm.makeError(name: name, message: message, hasMessage: hasMessage)
                let root = vm.pinRoot(errVal)
                materialized[idx] = root
                if let stack {
                    let stVal = try vm.allocString(stack)
                    let sm = vm.pushTempRoot(stVal)
                    try vm.defineOwnProperty(vm.getRoot(root), atomId: vm.internAtom("stack"), value: vm.tempRoot(at: sm), attrs: .builtinMethod)
                    vm.popTempRoots(to: sm)
                }
                if let cause {
                    let cVal = try decode(cause)
                    let cm = vm.pushTempRoot(cVal)
                    try vm.defineOwnProperty(vm.getRoot(root), atomId: vm.internAtom("cause"), value: vm.tempRoot(at: cm), attrs: .builtinMethod)
                    vm.popTempRoots(to: cm)
                }
                return vm.getRoot(root)

            case .webObject(let className, let fields):
                let state = vm.pushTempRoot(.object(try vm.allocObjectCell(inlineCap: UInt16(fields.count), proto: .null)))
                defer { vm.popTempRoots(to: state) }
                for (name, valueIdx) in fields {
                    let value = try decode(valueIdx)
                    try vm.setProperty(vm.tempRoot(at: state), atomId: vm.internAtom(name), value: value)
                }
                materialized[idx] = vm.pinRoot(try vm.makeWebClone(className, state: vm.tempRoot(at: state)))
                return vm.getRoot(materialized[idx]!)

            case .messagePort(let portId):
                let attachFn = vm.getGlobal("__ch_attachMessagePort")
                guard vm.isCallable(attachFn) else {
                    throw VMError.jsException("DataCloneError: MessagePort is not installed in target realm")
                }
                let fnMark = vm.pushTempRoot(attachFn)
                defer { vm.popTempRoots(to: fnMark) }
                let portObj = try vm.call(vm.tempRoot(at: fnMark), thisVal: .undefined, args: [.number(Double(portId))])
                materialized[idx] = vm.pinRoot(portObj)
                return vm.getRoot(materialized[idx]!)
            }
        }

        return try decode(rootIndex)
    }
}

// MARK: - Thread-Safe Cross-VM MessagePort & BroadcastChannel Registries

/// Process-wide thread-safe registry backing `MessageChannel`, `MessagePort`, `Worker` channels,
/// and `node:worker_threads` `parentPort`.
public final class JSMessagePortRegistry: @unchecked Sendable {
    public static let shared = JSMessagePortRegistry()

    /// The functions of the VM that owns a port.
    private struct Owner {
        let loop: JSEventLoop
        let onDeliver: HostRoot
        let onPeerClose: HostRoot?

        func release(on vm: JSVM) {
            vm.unpinRoot(onDeliver)
            if let onPeerClose { vm.unpinRoot(onPeerClose) }
        }
    }

    private final class PortEndpoint: @unchecked Sendable {
        struct State {
            var peerId: Int64
            var closed: Bool = false
            var closeWhenEmpty: Bool = false
            /// The other port is closed. This port closes after its last message.
            var peerClosed: Bool = false
            var started: Bool = false
            var refed: Bool = false // true only while holding an asyncOp on the event loop of the owner
            var owner: Owner? = nil
            var queue: [JSStructuredWireValue] = []
            var drainScheduled: Bool = false
            var endScheduled: Bool = false
        }
        let id: Int64
        let state: ChamoisLock<State>

        init(id: Int64, peerId: Int64) {
            self.id = id
            self.state = ChamoisLock(initialState: State(peerId: peerId))
        }
    }

    private struct Table {
        var nextId: Int64 = 1
        var endpoints: [Int64: PortEndpoint] = [:]
    }

    private let table = ChamoisLock<Table>(initialState: Table())

    private init() {}

    /// Creates a new entangled pair of `MessagePort` endpoint IDs `(port1Id, port2Id)`.
    public func createChannel() -> (Int64, Int64) {
        table.withLock { t in
            let id1 = t.nextId
            let id2 = t.nextId + 1
            t.nextId += 2
            t.endpoints[id1] = PortEndpoint(id: id1, peerId: id2)
            t.endpoints[id2] = PortEndpoint(id: id2, peerId: id1)
            return (id1, id2)
        }
    }

    /// Attaches a JS delivery callback on `vm` to `portId`. It gets the message, and `true` when the message is an error.
    /// Delivery remains paused until `start(portId:)` is called (or `startImmediately == true`).
    /// `onPeerClose` runs after the last message when the other port is closed, and it must then close this port. Without
    /// it, this port closes at that time.
    // @ref LLP 0007#message-ports -- a port must not keep the event loop running after the other port is closed
    public func attach(
        portId: Int64,
        on vm: JSVM,
        onDeliver: JSValue,
        onPeerClose: JSValue? = nil,
        startImmediately: Bool = false,
        refEventLoop: Bool = false
    ) {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        let loop = vm.ensureEventLoop()
        let owner = Owner(loop: loop, onDeliver: vm.pinRoot(onDeliver), onPeerClose: onPeerClose.map { vm.pinRoot($0) })
        var unused: Owner? = nil
        var oldLoopToUnref: JSEventLoop? = nil
        ep.state.withLock { s in
            if s.closed {
                unused = owner
                return
            }
            unused = s.owner
            if s.refed, let prevLoop = s.owner?.loop {
                oldLoopToUnref = prevLoop
                s.refed = false
            }
            s.owner = owner
            if startImmediately {
                s.started = true
            }
            if refEventLoop && !s.refed {
                s.refed = true
                loop.beginAsyncOp()
            }
            scheduleLocked(ep: ep, &s)
        }
        unused?.release(on: vm)
        if let oldLoopToUnref { oldLoopToUnref.endAsyncOp() }
    }

    /// Starts message dispatch on `portId` and flushes any queued messages onto its owning event loop.
    public func start(portId: Int64, refEventLoop: Bool = true) {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        ep.state.withLock { s in
            guard !s.closed else { return }
            s.started = true
            if refEventLoop, !s.refed, let loop = s.owner?.loop {
                s.refed = true
                loop.beginAsyncOp()
            }
            scheduleLocked(ep: ep, &s)
        }
    }

    /// Keeps the next messages in the queue until `start(portId:)`.
    @_spi(ChamoisInternal)
    public func stop(portId: Int64) {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        ep.state.withLock { $0.started = false }
    }

    /// Toggles whether this port keeps its owning `JSEventLoop` alive.
    public func setRef(portId: Int64, refed: Bool) {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        ep.state.withLock { s in
            guard !s.closed, let loop = s.owner?.loop else { return }
            if refed && !s.refed {
                s.refed = true
                loop.beginAsyncOp()
            } else if !refed && s.refed {
                s.refed = false
                loop.endAsyncOp()
            }
        }
    }

    /// Posts an already-serialized wire message from `fromPortId` to its entangled peer endpoint.
    public func postMessage(fromPortId: Int64, wire: JSStructuredWireValue) {
        let peer: PortEndpoint? = table.withLock { t in
            guard let src = t.endpoints[fromPortId] else { return nil }
            let peerId = src.state.withLock { $0.closed ? Int64(0) : $0.peerId }
            guard peerId > 0 else { return nil }
            return t.endpoints[peerId]
        }
        let isQueued = peer?.state.withLock { s in
            guard !s.closed else { return false }
            s.queue.append(wire)
            if let peer { scheduleLocked(ep: peer, &s) }
            return true
        }
        if isQueued != true { closePorts(in: [wire]) }
    }

    /// Synchronously pops the next queued message from `portId` without waiting (for `receiveMessageOnPort`).
    public func receiveSync(portId: Int64) -> JSStructuredWireValue? {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return nil }
        return ep.state.withLock { s in
            guard !s.queue.isEmpty else { return nil }
            let wire = s.queue.removeFirst()
            scheduleLocked(ep: ep, &s)
            return wire
        }
    }

    /// Detaches `portId` from its current VM so it can be re-attached in a receiving VM while
    /// preserving all buffered incoming messages.
    public func detachForTransfer(portId: Int64, ownerVM: JSVM) {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        let (owner, wasRefed) = ep.state.withLock { s in
            defer {
                s.started = false
                s.drainScheduled = false
                s.endScheduled = false
                s.owner = nil
                s.refed = false
            }
            return (s.owner, s.refed)
        }
        owner?.release(on: ownerVM)
        if wasRefed { owner?.loop.endAsyncOp() }
    }

    /// Closes `portId`, releasing its roots and event-loop ref on `ownerVM` (if called on the VM thread)
    /// or posting cleanup to the event loop of its owner if called cross-thread. The other port closes after its last message.
    public func close(portId: Int64, ownerVM: JSVM? = nil) {
        let ep = table.withLock { $0.endpoints.removeValue(forKey: portId) }
        guard let ep else { return }
        let (owner, wasRefed, unread, peerId) = ep.state.withLock { s in
            defer {
                s.closed = true
                s.started = false
                s.queue.removeAll(keepingCapacity: false)
                s.owner = nil
                s.refed = false
            }
            return (s.owner, s.refed, s.queue, s.peerId)
        }
        if let owner {
            if let ownerVM {
                owner.release(on: ownerVM)
                if wasRefed { owner.loop.endAsyncOp() }
            } else {
                owner.loop.post { vm in
                    owner.release(on: vm)
                    if wasRefed { owner.loop.endAsyncOp() }
                }
            }
        }
        closePorts(in: unread)
        guard let peer = table.withLock({ $0.endpoints[peerId] }) else { return }
        peer.state.withLock { s in
            s.peerClosed = true
            scheduleLocked(ep: peer, &s)
        }
    }

    /// Closes the ports in messages that nobody can receive.
    private func closePorts(in wires: [JSStructuredWireValue]) {
        for wire in wires {
            for case .messagePort(let id) in wire.nodes { close(portId: id) }
        }
    }

    /// Marks `portId` to close automatically once all currently queued messages have been delivered
    /// (or immediately if the queue is already empty). Used when a worker exits so messages sent
    /// right before `self.close()` are never dropped.
    public func closeAfterDrain(portId: Int64, ownerVM: JSVM? = nil) {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        let shouldCloseNow = ep.state.withLock { s in
            if s.closed { return false }
            s.closeWhenEmpty = true
            scheduleLocked(ep: ep, &s)
            return s.queue.isEmpty
        }
        if shouldCloseNow {
            close(portId: portId, ownerVM: ownerVM)
        }
    }

    /// Closes all endpoints currently owned by `loop` when a worker VM exits cleanly or terminates.
    public func closeAllOwned(by loop: JSEventLoop, on vm: JSVM) {
        let ownedIds: [Int64] = table.withLock { t in
            var ids: [Int64] = []
            for (id, ep) in t.endpoints {
                let matches = ep.state.withLock { $0.owner?.loop === loop }
                if matches { ids.append(id) }
            }
            return ids
        }
        for id in ownedIds {
            close(portId: id, ownerVM: vm)
        }
    }

    /// Synchronously drains all currently queued messages on `portId` onto `vm` (must be called on
    /// `vm`'s thread). Used right before emitting a worker's `"exit"` lifecycle event so messages
    /// posted right before exit are never overtaken by `"exit"`, even if the worker exited before
    /// the parent constructor finished starting the port.
    public func drainNow(portId: Int64, on vm: JSVM) throws {
        guard let ep = table.withLock({ $0.endpoints[portId] }) else { return }
        try deliverMessages(ep: ep, loop: vm.ensureEventLoop(), vm: vm)
    }

    /// Posts the next work for the port to the event loop of its owner: the messages, and the end of the port after them.
    private func scheduleLocked(ep: PortEndpoint, _ s: inout PortEndpoint.State) {
        guard !s.closed, let loop = s.owner?.loop else { return }
        if s.started, !s.queue.isEmpty, !s.drainScheduled {
            s.drainScheduled = true
            loop.post { vm in
                ep.state.withLock { $0.drainScheduled = false }
                // After an error in a listener, the other messages come in a later turn of the event loop.
                defer { ep.state.withLock { self.scheduleLocked(ep: ep, &$0) } }
                try self.deliverMessages(ep: ep, loop: loop, vm: vm)
            }
        }
        // The end has its own turn. So it comes after the event of the port that was closed first, and before the exit of a
        // worker that had the other port.
        if s.peerClosed, !s.endScheduled, s.queue.isEmpty || s.drainScheduled {
            s.endScheduled = true
            loop.post { vm in
                ep.state.withLock { $0.endScheduled = false }
                try self.closeAfterPeer(ep: ep, loop: loop, vm: vm)
            }
        }
    }

    private func deliverMessages(ep: PortEndpoint, loop: JSEventLoop, vm: JSVM) throws {
        while true {
            let next: (wire: JSStructuredWireValue, owner: Owner)? = ep.state.withLock { s in
                guard !s.closed, s.started, let owner = s.owner, owner.loop === loop, !s.queue.isEmpty else { return nil }
                return (s.queue.removeFirst(), owner)
            }
            guard let next else { break }
            let callback = vm.pushTempRoot(vm.getRoot(next.owner.onDeliver))
            defer { vm.popTempRoots(to: callback) }
            var isError = false
            let message: Int
            do {
                message = vm.pushTempRoot(try next.wire.deserialize(into: vm))
            } catch {
                message = vm.pushTempRoot(try vm.errorValue(from: error))
                isError = true
            }
            _ = try vm.call(vm.tempRoot(at: callback), thisVal: .undefined, args: [vm.tempRoot(at: message), .bool(isError)])
            _ = try vm.drainMicrotasks()
        }
        if ep.state.withLock({ !$0.closed && $0.closeWhenEmpty && $0.queue.isEmpty }) {
            close(portId: ep.id, ownerVM: vm)
        }
    }

    /// Ends a port whose other port is closed.
    private func closeAfterPeer(ep: PortEndpoint, loop: JSEventLoop, vm: JSVM) throws {
        let owner: Owner? = ep.state.withLock { s in
            guard !s.closed, s.peerClosed, s.queue.isEmpty, s.owner?.loop === loop else { return nil }
            return s.owner
        }
        guard let owner else { return }
        guard let onPeerClose = owner.onPeerClose else { return close(portId: ep.id, ownerVM: vm) }
        let callback = vm.pushTempRoot(vm.getRoot(onPeerClose))
        defer { vm.popTempRoots(to: callback) }
        _ = try vm.call(vm.tempRoot(at: callback), thisVal: .undefined, args: [])
    }
}

/// Process-wide thread-safe registry backing Web & Node `BroadcastChannel`.
public final class JSBroadcastChannelRegistry: @unchecked Sendable {
    public static let shared = JSBroadcastChannelRegistry()

    private final class ChannelBox: @unchecked Sendable {
        let id: Int64
        let name: String
        let loop: JSEventLoop
        var closed: Bool = false
        var refed: Bool = false
        var onMessagePin: HostRoot?

        init(id: Int64, name: String, loop: JSEventLoop, onMessagePin: HostRoot) {
            self.id = id
            self.name = name
            self.loop = loop
            self.onMessagePin = onMessagePin
        }
    }

    private struct State {
        var nextId: Int64 = 1
        var byId: [Int64: ChannelBox] = [:]
        var byName: [String: [Int64]] = [:]
    }

    private let state = ChamoisLock<State>(initialState: State())

    private init() {}

    public func open(name: String, on vm: JSVM, onMessage: JSValue) -> Int64 {
        let loop = vm.ensureEventLoop()
        let pin = vm.pinRoot(onMessage)
        return state.withLock { s in
            let id = s.nextId
            s.nextId += 1
            let box = ChannelBox(id: id, name: name, loop: loop, onMessagePin: pin)
            s.byId[id] = box
            s.byName[name, default: []].append(id)
            return id
        }
    }

    public func setRef(id: Int64, refed: Bool) {
        state.withLock { s in
            guard let box = s.byId[id], !box.closed else { return }
            if refed && !box.refed {
                box.refed = true
                box.loop.beginAsyncOp()
            } else if !refed && box.refed {
                box.refed = false
                box.loop.endAsyncOp()
            }
        }
    }

    public func post(fromId: Int64, wire: JSStructuredWireValue) {
        let targets: [(loop: JSEventLoop, pin: HostRoot, id: Int64)] = state.withLock { s in
            guard let src = s.byId[fromId], !src.closed else { return [] }
            guard let peerIds = s.byName[src.name] else { return [] }
            var out: [(JSEventLoop, HostRoot, Int64)] = []
            for pid in peerIds where pid != fromId {
                if let dst = s.byId[pid], !dst.closed, let pin = dst.onMessagePin {
                    out.append((dst.loop, pin, dst.id))
                }
            }
            return out
        }
        for target in targets {
            let targetId = target.id
            let targetPin = target.pin
            target.loop.post { vm in
                let stillOpen = self.state.withLock { s in
                    guard let b = s.byId[targetId], !b.closed else { return false }
                    return true
                }
                guard stillOpen else { return }
                let cb = vm.getRoot(targetPin)
                let cbMark = vm.pushTempRoot(cb)
                defer { vm.popTempRoots(to: cbMark) }
                let msg = try wire.deserialize(into: vm)
                let mIdx = vm.pushTempRoot(msg)
                _ = try vm.call(vm.tempRoot(at: cbMark), thisVal: .undefined, args: [vm.tempRoot(at: mIdx)])
            }
        }
    }

    public func close(id: Int64, on vm: JSVM) {
        let removed: (pin: HostRoot?, loop: JSEventLoop, wasRefed: Bool)? = state.withLock { s in
            guard let box = s.byId.removeValue(forKey: id) else { return nil }
            box.closed = true
            if var list = s.byName[box.name] {
                list.removeAll { $0 == id }
                if list.isEmpty { s.byName.removeValue(forKey: box.name) }
                else { s.byName[box.name] = list }
            }
            let pin = box.onMessagePin
            box.onMessagePin = nil
            let wasRefed = box.refed
            box.refed = false
            return (pin, box.loop, wasRefed)
        }
        if let removed {
            if let pin = removed.pin { vm.unpinRoot(pin) }
            if removed.wasRefed { removed.loop.endAsyncOp() }
        }
    }

    public func closeAllOwned(by loop: JSEventLoop, on vm: JSVM) {
        let ids: [Int64] = state.withLock { s in
            s.byId.values.filter { $0.loop === loop }.map { $0.id }
        }
        for id in ids {
            close(id: id, on: vm)
        }
    }
}
