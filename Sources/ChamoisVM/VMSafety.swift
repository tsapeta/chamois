import CChamoisABI
import ChamoisCore
#if !CHAMOIS_NO_FOUNDATION_API
import struct Foundation.Data
#endif

/// Opt-in concurrency enforcement mode for a `JSVM` instance.
///
/// Independent `JSVM` instances share no mutable global state and already execute safely in parallel
/// on separate threads. This option controls synchronization when a single `JSVM` instance may be
/// touched from more than one thread.
// @ref LLP 0005#no-actor-for-jsvm -- JSVM stays non-Sendable with opt-in thread safety instead of a Swift actor
public enum VMThreadSafetyMode: UInt8, Sendable, Equatable {
    /// Zero synchronization overhead (default). Caller ensures single-threaded or externally serialized access.
    case unchecked = 0
    /// Verifies on every VM boundary entry that the current `pthread_t` matches the VM's owner thread.
    /// Costs a single thread-id compare (~1 ns) with zero locking or heap allocation.
    case assertSingleThread = 1
    /// Serializes all VM boundary entries with an allocation-free re-entrant `os_unfair_lock`.
    /// Re-entrant on the owning thread so JS -> Swift `NativeFunction` callbacks can re-enter safely.
    case locked = 2
}

/// Configuration options for constructing a `JSVM`.
public struct JSVMConfiguration: Sendable, Equatable {
    /// Thread-safety enforcement mode for this VM instance. Defaults to `.unchecked`.
    public var threadSafety: VMThreadSafetyMode

    /// When `true`, validates that every heap-tagged `JSValue` crossing a Swift <-> VM boundary
    /// points to an 8-byte-aligned live cell in this VM's cage with a matching `ChCellHeader.kind`
    /// and valid metadata. The VM also gets heap offsets that other VMs do not use, so that a value
    /// of another VM is always out of bounds. This works for six VMs with the default heap sizes at
    /// the same time. The check finds most, but not all, foreign values of further VMs, of forks,
    /// and of VMs from the same disk snapshot.
    /// Defaults to `false` for zero hot-path overhead.
    public var validateForeignValues: Bool

    /// When `true`, skips the full-file `.chbc` v2 checksum scan on `MappedBytecodeImage` loads
    /// (still verifies magic, version, opcode count, header checksum, section bounds, and lazily
    /// verifies every executed function on first run). Intended for code-signed app bundles so
    /// untouched bytecode pages never fault in from flash at startup. Defaults to `false`.
    public var skipBytecodeChecksum: Bool

    /// When `true`, `loadModule` and `loadMappedModule` automatically attach any matching
    /// statically linked `ChAotModule` registered via `chamois_register_static_aot_module`
    /// (zero-dlopen iOS / embedded AOT). Checks a single atomic counter when no static modules
    /// are linked. Defaults to `true`.
    public var autoAttachStaticAOT: Bool

    /// When `true`, script code can make code from strings: `eval`, `Function`, and the
    /// generator and async function constructors. They also need a compiler
    /// (`JSVM.dynamicCodeCompiler`). When `false`, each of them throws an `EvalError`, as a
    /// browser does under a Content Security Policy without `unsafe-eval`. Set it to `false` for
    /// a VM that runs code that you do not trust. Defaults to `true`.
    public var allowsDynamicCode: Bool

    /// The longest source, in UTF-8 bytes, that one `eval` or `Function` call can compile. A
    /// longer source throws a `RangeError`. Defaults to 16 MiB.
    public var maxDynamicCodeBytes: Int

    public init(
        threadSafety: VMThreadSafetyMode = .unchecked,
        validateForeignValues: Bool = false,
        skipBytecodeChecksum: Bool = false,
        autoAttachStaticAOT: Bool = true,
        allowsDynamicCode: Bool = true,
        maxDynamicCodeBytes: Int = 16 * 1024 * 1024
    ) {
        self.threadSafety = threadSafety
        self.validateForeignValues = validateForeignValues
        self.skipBytecodeChecksum = skipBytecodeChecksum
        self.autoAttachStaticAOT = autoAttachStaticAOT
        self.allowsDynamicCode = allowsDynamicCode
        self.maxDynamicCodeBytes = maxDynamicCodeBytes
    }
}

private let vmIdGenerator = ChamoisLock<UInt32>(initialState: 1)

@inline(__always)
func allocateNextVMId() -> UInt32 {
    vmIdGenerator.withLock { next in
        let id = next
        next &+= 1
        if next == 0 { next = 1 }
        return id
    }
}

/// Stack-only, non-copyable RAII token guarding one entry into a `JSVM` concurrency boundary.
/// Uses `unowned(unsafe)` so acquiring and releasing the guard performs zero ARC retain/release traffic
/// and zero heap allocation.
public struct VMLockToken: ~Copyable {
    @usableFromInline
    unowned(unsafe) let vm: JSVM
    @usableFromInline
    let didLock: Bool

    @inline(__always)
    @usableFromInline
    init(vm: JSVM) {
        self.vm = vm
        switch vm.threadSafetyMode {
        case .unchecked:
            self.didLock = false
        case .assertSingleThread:
            let cur = ch_current_thread_id()
            precondition(
                cur == vm.ownerThreadId,
                "Chamois JSVM thread-safety violation: VM #\(vm.vmId) is bound to thread 0x\(String(vm.ownerThreadId, radix: 16)), accessed from 0x\(String(cur, radix: 16)). Use JSVMConfiguration(threadSafety: .locked) or bindToCurrentThread()."
            )
            self.didLock = false
        case .locked:
            ch_reentrant_lock(vm.reentrantLock!)
            self.didLock = true
        }
    }

    @inline(__always)
    public consuming func release() {
        // Consuming `self` runs `deinit` immediately.
    }

    /// Borrowing barrier that extends the non-copyable token's lifetime through the end of a `defer` scope.
    @inline(__always)
    public borrowing func keepAlive() {}

    @inline(__always)
    deinit {
        if didLock {
            ch_reentrant_unlock(vm.reentrantLock!)
        }
    }
}

/// `Sendable` wrapper for sharing a `.locked`-mode `JSVM` safely across Swift concurrency tasks and threads.
///
/// A plain `JSVM` is intentionally non-`Sendable` so Swift 6 catches accidental cross-thread capture
/// of `.unchecked` VMs at compile time. Wrap a `.locked` VM in `LockedJSVM` to share it across threads.
// @ref LLP 0005#cross-vm-isolation -- Sendable wrapper enforcing re-entrant lock and vmId isolation
public struct LockedJSVM: @unchecked Sendable {
    private let vm: JSVM

    public init(_ vm: JSVM) {
        precondition(
            vm.configuration.threadSafety == .locked,
            "LockedJSVM requires JSVMConfiguration(threadSafety: .locked)"
        )
        self.vm = vm
    }

    public init(
        nurseryBytes: Int = 2 * 1024 * 1024,
        oldSemiSpaceBytes: Int = 6 * 1024 * 1024,
        maxOldSemiSpaceBytes: Int? = nil,
        launchNurseryBytes: Int = 0,
        maxNurseryBytes: Int? = nil,
        regStackCapacity: Int = 262_144,
        frameStackCapacity: Int = 8_192,
        validateForeignValues: Bool = false
    ) {
        self.vm = JSVM(
            nurseryBytes: nurseryBytes,
            oldSemiSpaceBytes: oldSemiSpaceBytes,
            maxOldSemiSpaceBytes: maxOldSemiSpaceBytes,
            launchNurseryBytes: launchNurseryBytes,
            maxNurseryBytes: maxNurseryBytes,
            regStackCapacity: regStackCapacity,
            frameStackCapacity: frameStackCapacity,
            configuration: JSVMConfiguration(
                threadSafety: .locked,
                validateForeignValues: validateForeignValues
            )
        )
    }

    public var vmId: UInt32 { vm.vmId }

    /// Execute a batch of operations on the underlying VM under a single exclusive lock acquisition.
    /// Passes `borrowing JSVM` to avoid unnecessary ARC retains inside the critical section.
    @inline(__always)
    public func withVM<R>(_ body: (borrowing JSVM) throws -> R) rethrows -> R {
        try vm.withExclusiveAccess(body)
    }
}

// MARK: - Portable Cross-Runtime Value Representation

/// The bytes of a buffer in a `JSTransferValue`: `Data` for programs that use Foundation (LLP 0006#program-start).
#if CHAMOIS_NO_FOUNDATION_API
public typealias JSTransferBytes = [UInt8]
#else
public typealias JSTransferBytes = Data
#endif

/// Safe, `Sendable`, realm-independent value snapshot for passing structured JS data across threads
/// or between distinct `JSVM` runtimes without risking raw 32-bit cage offset aliasing.
public enum JSTransferValue: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let key: String
        public let value: JSTransferValue

        public init(key: String, value: JSTransferValue) {
            self.key = key
            self.value = value
        }
    }

    case undefined
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSTransferValue])
    case object([Entry])
    case arrayBuffer(JSTransferBytes)
    case uint8Array(JSTransferBytes)
    case int32Array([Int32])
    case float64Array([Double])
}

// MARK: - JSVM Boundary Guards, Foreign-Value Validation, & Cross-Runtime Transfer

public extension JSVM {
    /// Acquire a stack-only non-copyable RAII concurrency guard directly.
    /// Useful when manually bracketing multiple VM calls under one lock acquisition.
    @inline(__always)
    func acquireBoundaryToken() -> VMLockToken {
        VMLockToken(vm: self)
    }

    /// Internal zero-overhead concurrency boundary helper.
    @inline(__always)
    func withBoundary<R>(_ body: () throws -> R) rethrows -> R {
        if threadSafetyMode == .unchecked {
            return try body()
        }
        let token = VMLockToken(vm: self)
        defer { token.keepAlive() }
        return try body()
    }

    /// Acquire exclusive access to this VM for an entire closure (single lock acquisition in `.locked` mode,
    /// single thread check in `.assertSingleThread` mode, zero overhead in `.unchecked` mode).
    @inline(__always)
    func withExclusiveAccess<R>(_ body: (borrowing JSVM) throws -> R) rethrows -> R {
        if threadSafetyMode == .unchecked {
            return try body(self)
        }
        let token = VMLockToken(vm: self)
        defer { token.keepAlive() }
        return try body(self)
    }

    /// Re-bind an `.assertSingleThread` VM to the calling thread during an explicit, externally
    /// synchronized thread handoff (for example, after constructing the VM on a setup thread).
    func bindToCurrentThread() {
        ownerThreadId = ch_current_thread_id()
    }

    /// Returns `true` if `val` is a primitive or a valid live cell belonging to this VM's cage.
    @inline(__always)
    func isValidValue(_ val: JSValue) -> Bool {
        if !val.isHeapPtr {
            if let cap = val.asHostCap {
                let idx = Int(cap.raw)
                return idx > 0 && idx < hostObjectCapacity
            }
            return true
        }
        guard let ptr = val.asPtr, !ptr.isNull else { return false }
        let tag = val.raw & CH_PTAG_MASK
        let liveNursery = statePtr.pointee.nurseryPtr
        guard heap.isValidLiveCellOffset(ptr.raw, liveNurseryPtr: liveNursery, expectedTag: tag) else {
            return false
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_OBJECT:
            return shapes.isValidShapeId(hdr.extra)
        case CH_CELL_CLOSURE:
            // A closure of a `.chbc` function that did not run yet has no function entry.
            if hdr.extra & CH_UNMAT_FN_BIT != 0 { return Int(hdr.extra & ~CH_UNMAT_FN_BIT) < mappedSlotCount }
            return Int(hdr.extra) < registeredFunctionCount
        case CH_CELL_NATIVE_FN:
            if (hdr.flags & UInt8(CH_FLAG_JSI_HOST_FN)) != 0 {
                let idx = Int(hdr.extra)
                return idx > 0 && idx < jsiHostFunctions.count && jsiHostFunctions[idx] != nil
            }
            return Int(hdr.extra) < registeredNativeFunctionCount
        case CH_CELL_HOST_OBJECT:
            let ho = raw.load(as: ChHostObjectCell.self)
            return isValidHostObjectId(ho.hostId)
        case CH_CELL_JSI_HOST_OBJ:
            let idx = Int(hdr.extra)
            return idx > 0 && idx < jsiHostObjects.count && jsiHostObjects[idx] != nil
        case CH_CELL_NATIVE_STATE:
            let idx = Int(hdr.extra)
            return idx == 0 || (idx < nativeStates.count && nativeStates[idx] != nil)
        default:
            return true
        }
    }

    /// Validate that `val` is safe to use inside this VM, throwing `VMError.foreignValue` if invalid.
    func validateValue(_ val: JSValue) throws {
        if !isValidValue(val) {
            throw VMError.foreignValue(
                "JSValue 0x\(String(val.raw, radix: 16)) is not a valid live cell in VM #\(vmId) (foreign runtime value or stale unrooted pointer)"
            )
        }
    }

    @inline(__always)
    func validateValueIfEnabled(_ val: JSValue) throws {
        if validateForeignValues {
            try validateValue(val)
        }
    }

    /// Acquire concurrency boundaries on two VMs in deterministic `vmId` order to prevent AB-BA deadlocks.
    @inline(__always)
    static func withOrderedLocks<R>(_ a: JSVM, _ b: JSVM, _ body: () throws -> R) rethrows -> R {
        if a === b {
            return try a.withBoundary(body)
        }
        if a.vmId < b.vmId {
            return try a.withBoundary {
                try b.withBoundary(body)
            }
        } else {
            return try b.withBoundary {
                try a.withBoundary(body)
            }
        }
    }

    // MARK: - Portable Export / Import (`JSTransferValue`)

    /// Export a JS value from this VM into a `Sendable`, realm-independent `JSTransferValue`.
    /// Rejects closures, native functions, HostObjects, Symbols, detached ArrayBuffers, and cyclic graphs.
    func exportTransferValue(_ val: JSValue) throws -> JSTransferValue {
        try withBoundary {
            syncFromC()
            try validateValueIfEnabled(val)
            var visited = Set<UInt32>()
            return try exportTransferValueInner(val, visited: &visited, depth: 0)
        }
    }

    private func exportTransferValueInner(
        _ val: JSValue,
        visited: inout Set<UInt32>,
        depth: Int
    ) throws -> JSTransferValue {
        guard depth < 64 else {
            throw VMError.foreignValue("Value exceeds maximum transfer nesting depth (64)")
        }
        if val.isUndefined { return .undefined }
        if val.isNull { return .null }
        if let b = val.asBool { return .bool(b) }
        if let n = val.asNumber { return .number(n) }
        if val.isCell {
            if isSymbolValue(val) {
                throw VMError.foreignValue("Symbols cannot be transferred across runtimes")
            }
            throw VMError.foreignValue("Cell values (e.g. BigInt) cannot be exported as JSTransferValue")
        }
        if val.isString {
            return .string(readString(val) ?? "")
        }
        if val.isClosure {
            throw VMError.foreignValue("Closures cannot be transferred across runtimes")
        }
        guard val.isObject, let ptr = val.asPtr, !ptr.isNull else {
            throw VMError.foreignValue("Unsupported value cannot be transferred across runtimes")
        }
        let raw = heap.rawPtr(ptr)
        let hdr = raw.load(as: ChCellHeader.self)
        switch UInt32(hdr.kind) {
        case CH_CELL_ARRAY:
            guard visited.insert(ptr.raw).inserted else {
                throw VMError.foreignValue("Cyclic array cannot be exported as JSTransferValue")
            }
            defer { visited.remove(ptr.raw) }
            let ac = raw.load(as: ChArrayCell.self)
            let len = Int(ac.header.extra)
            if ac.storage == 0 && len > 0 {
                throw VMError.foreignValue("Sparse unbacked array cannot be exported as JSTransferValue")
            }
            var out: [JSTransferValue] = []
            out.reserveCapacity(len)
            if len > 0 {
                let stPtr = HeapPtr32(unchecked: ac.storage)
                if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                    let da = heap.rawPtr(stPtr).load(as: ChDoubleArrayCell.self)
                    let count = min(len, Int(da.len))
                    let doubles = heap.rawPtr(stPtr)
                        .advanced(by: MemoryLayout<ChDoubleArrayCell>.stride)
                        .assumingMemoryBound(to: Double.self)
                    for i in 0..<count {
                        out.append(.number(doubles[i]))
                    }
                    for _ in count..<len { out.append(.undefined) }
                } else {
                    let sa = heap.rawPtr(stPtr).load(as: ChSmallValueArrayCell.self)
                    let count = min(len, Int(sa.len))
                    let slots = heap.rawPtr(stPtr)
                        .advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                        .assumingMemoryBound(to: UInt32.self)
                    for i in 0..<count {
                        let elem = heap.unpackSmallValue(SmallValue(raw: slots[i]))
                        out.append(try exportTransferValueInner(elem, visited: &visited, depth: depth + 1))
                    }
                    for _ in count..<len { out.append(.undefined) }
                }
            }
            return .array(out)

        case CH_CELL_OBJECT:
            guard visited.insert(ptr.raw).inserted else {
                throw VMError.foreignValue("Cyclic object cannot be exported as JSTransferValue")
            }
            defer { visited.remove(ptr.raw) }
            if shapes.hasLazyProps(hdr.extra) {
                let objIdx = pushTempRoot(val)
                defer { popTempRoots(to: objIdx) }
                try materializeAllLazyProperties(tempRoot(at: objIdx))
                let curPtr = tempRoot(at: objIdx).asPtr!
                let curRaw = heap.rawPtr(curPtr)
                let curHdr = curRaw.load(as: ChCellHeader.self)
                let ordered = shapes.orderedEntries(of: curHdr.extra, enumerableOnly: true)
                var entries: [JSTransferValue.Entry] = []
                entries.reserveCapacity(ordered.count)
                for (atomId, _) in ordered {
                    let key = atomName(atomId)
                    if key.hasPrefix(JSVM.symPrefix) || key.hasPrefix(JSVM.privPrefix) || key.hasPrefix(JSVM.internalPrefix) { continue }
                    let slotVal = try getPropertyThrowing(tempRoot(at: objIdx), atomId: atomId)
                    let exported = try exportTransferValueInner(slotVal, visited: &visited, depth: depth + 1)
                    entries.append(JSTransferValue.Entry(key: key, value: exported))
                }
                return .object(entries)
            }
            let shapeId = hdr.extra
            let ordered = shapes.orderedEntries(of: shapeId, enumerableOnly: true)
            var entries: [JSTransferValue.Entry] = []
            entries.reserveCapacity(ordered.count)
            let objCell = raw.load(as: ChObjectCell.self)
            let inlineSlots = raw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            for (atomId, slot) in ordered {
                let key = atomName(atomId)
                if key.hasPrefix(JSVM.symPrefix) || key.hasPrefix(JSVM.privPrefix) || key.hasPrefix(JSVM.internalPrefix) { continue }
                let slotVal: JSValue
                if slot < hdr.aux {
                    slotVal = heap.unpackSmallValue(SmallValue(raw: inlineSlots[Int(slot)]))
                } else if objCell.overflow != 0 {
                    let ovfRaw = heap.rawPtr(HeapPtr32(unchecked: objCell.overflow))
                    let ovfSlots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    slotVal = heap.unpackSmallValue(SmallValue(raw: ovfSlots[(Int(slot) - Int(hdr.aux))]))
                } else {
                    slotVal = .undefined
                }
                if slotVal.isObject, let sp = slotVal.asPtr, !sp.isNull,
                   UInt32(heap.rawPtr(sp).load(as: ChCellHeader.self).kind) == CH_CELL_ACCESSOR {
                    continue
                }
                let child = try exportTransferValueInner(slotVal, visited: &visited, depth: depth + 1)
                entries.append(JSTransferValue.Entry(key: key, value: child))
            }
            return .object(entries)

        case CH_CELL_ARRAY_BUFFER:
            let ab = raw.load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.foreignValue("Detached ArrayBuffer cannot be transferred")
            }
            let byteLen = Int(ab.header.extra)
            if byteLen == 0 { return .arrayBuffer(JSTransferBytes()) }
            guard let dataPtr = ab.data else { return .arrayBuffer(JSTransferBytes()) }
            return .arrayBuffer(JSTransferBytes(UnsafeRawBufferPointer(start: dataPtr, count: byteLen)))

        case CH_CELL_TYPED_ARRAY:
            let ta = raw.load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.foreignValue("TypedArray has no backing ArrayBuffer")
            }
            let ab = heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.foreignValue("TypedArray with detached ArrayBuffer cannot be transferred")
            }
            let count = Int(ta.header.extra)
            let byteOff = Int(ta.byteOffset)
            switch UInt32(ta.header.aux) {
            case CH_TA_UINT8:
                if count == 0 { return .uint8Array(JSTransferBytes()) }
                guard let dataPtr = ab.data else { return .uint8Array(JSTransferBytes()) }
                return .uint8Array(JSTransferBytes(UnsafeRawBufferPointer(start: dataPtr.advanced(by: byteOff), count: count)))
            case CH_TA_INT32:
                if count == 0 { return .int32Array([]) }
                guard let dataPtr = ab.data else { return .int32Array([]) }
                var arr = Array<Int32>(repeating: 0, count: count)
                arr.withUnsafeMutableBytes { dst in
                    if let dstBase = dst.baseAddress {
                        memcpy(dstBase, dataPtr.advanced(by: byteOff), count * 4)
                    }
                }
                return .int32Array(arr)
            case CH_TA_FLOAT64:
                if count == 0 { return .float64Array([]) }
                guard let dataPtr = ab.data else { return .float64Array([]) }
                var arr = Array<Double>(repeating: 0, count: count)
                arr.withUnsafeMutableBytes { dst in
                    if let dstBase = dst.baseAddress {
                        memcpy(dstBase, dataPtr.advanced(by: byteOff), count * 8)
                    }
                }
                return .float64Array(arr)
            default:
                throw VMError.foreignValue("Unsupported TypedArray kind")
            }

        default:
            throw VMError.foreignValue("Cell kind \(hdr.kind) (e.g. HostObject / NativeFunction) cannot be transferred across runtimes")
        }
    }

    /// Materialize a `JSTransferValue` into this VM's heap cage (`borrowing` avoids unnecessary copies).
    func importTransferValue(_ transfer: borrowing JSTransferValue) throws -> JSValue {
        let token = acquireBoundaryToken()
        defer { token.keepAlive() }
        return try importTransferValueInner(transfer)
    }

    private func importTransferValueInner(_ transfer: borrowing JSTransferValue) throws -> JSValue {
        switch transfer {
        case .undefined:
            return .undefined
        case .null:
            return .null
        case .bool(let b):
            return .bool(b)
        case .number(let n):
            return .number(n)
        case .string(let s):
            return try allocString(s)
        case .array(let items):
            let count = items.count
            var allNumbers = count > 0
            if allNumbers {
                for i in 0..<count {
                    if case .number = items[i] { continue }
                    allNumbers = false
                    break
                }
            }
            if allNumbers {
                let arrVal = try allocArray(capacity: Swift.max(count, 4), elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                if let arrPtr = arrVal.asPtr {
                    let ac = heap.rawPtr(arrPtr).assumingMemoryBound(to: ChArrayCell.self)
                    let stPtr = HeapPtr32(unchecked: ac.pointee.storage)
                    let da = heap.rawPtr(stPtr).assumingMemoryBound(to: ChDoubleArrayCell.self)
                    let dst = heap.rawPtr(stPtr)
                        .advanced(by: MemoryLayout<ChDoubleArrayCell>.stride)
                        .assumingMemoryBound(to: Double.self)
                    for i in 0..<count {
                        if case .number(let d) = items[i] { dst[i] = d }
                    }
                    da.pointee.len = UInt32(count)
                    ac.pointee.header.extra = UInt32(count)
                }
                return arrVal
            }
            let arrVal = try allocArray(capacity: Swift.max(count, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = tempRoots.count
            let arrIdx = pushTempRoot(arrVal)
            defer { popTempRoots(to: mark) }
            for i in 0..<count {
                let elemVal = try importTransferValueInner(items[i])
                try arrayPush(arrayVal: tempRoot(at: arrIdx), element: elemVal)
            }
            return tempRoot(at: arrIdx)

        case .object(let entries):
            let objPtr = try allocObjectCell(inlineCap: UInt16(Swift.max(entries.count, 4)))
            let mark = tempRoots.count
            let objIdx = pushTempRoot(.object(objPtr))
            defer { popTempRoots(to: mark) }
            for i in 0..<entries.count {
                let val = try importTransferValueInner(entries[i].value)
                let atom = internAtom(entries[i].key)
                try setProperty(tempRoot(at: objIdx), atomId: atom, value: val)
            }
            return tempRoot(at: objIdx)

        case .arrayBuffer(let data):
            return try data.withUnsafeBytes { raw in
                try allocArrayBuffer(copying: raw.bindMemory(to: UInt8.self))
            }

        case .uint8Array(let data):
            return try data.withUnsafeBytes { raw in
                try allocTypedArray(copying: raw.bindMemory(to: UInt8.self)).typedArray
            }

        case .int32Array(let ints):
            let (ta, ab) = try allocTypedArray(kind: UInt16(CH_TA_INT32), length: ints.count)
            if !ints.isEmpty, let abPtr = ab.asPtr {
                let cell = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
                if let dst = cell.data {
                    ints.withUnsafeBytes { src in
                        if let srcBase = src.baseAddress {
                            memcpy(dst, srcBase, ints.count * 4)
                        }
                    }
                }
            }
            return ta

        case .float64Array(let doubles):
            let (ta, ab) = try allocTypedArray(kind: UInt16(CH_TA_FLOAT64), length: doubles.count)
            if !doubles.isEmpty, let abPtr = ab.asPtr {
                let cell = heap.rawPtr(abPtr).load(as: ChArrayBufferCell.self)
                if let dst = cell.data {
                    doubles.withUnsafeBytes { src in
                        if let srcBase = src.baseAddress {
                            memcpy(dst, srcBase, doubles.count * 8)
                        }
                    }
                }
            }
            return ta
        }
    }

    // MARK: - Direct Cage-to-Cage Clone & Zero-Copy ArrayBuffer Transfer

    /// Deep-clone a JS value directly from `source` into `self` without intermediate JSON or Swift boxing.
    /// Acquires locks on both VMs in deterministic `vmId` order when `.locked` mode is enabled.
    func clone(_ value: JSValue, from source: JSVM) throws -> JSValue {
        if self === source {
            let snapshot = try exportTransferValue(value)
            return try importTransferValue(snapshot)
        }
        return try JSVM.withOrderedLocks(self, source) {
            source.syncFromC()
            try source.validateValueIfEnabled(value)
            var visited = Set<UInt32>()
            return try cloneDirectFromDistinctVM(value, source: source, visited: &visited, depth: 0)
        }
    }

    private func cloneDirectFromDistinctVM(
        _ val: JSValue,
        source: JSVM,
        visited: inout Set<UInt32>,
        depth: Int
    ) throws -> JSValue {
        guard depth < 64 else {
            throw VMError.foreignValue("Value exceeds maximum clone nesting depth (64)")
        }
        if !val.isHeapPtr {
            if val.isHostCap {
                throw VMError.foreignValue("HostCap values cannot be cloned across runtimes")
            }
            return val
        }
        if val.isCell {
            if source.isSymbolValue(val) {
                throw VMError.foreignValue("Symbols cannot be cloned across runtimes")
            }
            if source.isBigIntValue(val), let parts = source.readBigIntParts(val) {
                return try allocBigIntParts(parts)
            }
            throw VMError.foreignValue("Cell value cannot be cloned across runtimes")
        }
        if val.isString {
            guard let bytes = source.readStringBytes(val) else {
                return try allocString("")
            }
            return try allocStringInline(bytes: bytes)
        }
        if val.isClosure {
            throw VMError.foreignValue("Closures cannot be cloned across runtimes")
        }
        guard val.isObject, let srcPtr = val.asPtr, !srcPtr.isNull else {
            throw VMError.foreignValue("Unsupported value cannot be cloned across runtimes")
        }
        let srcRaw = source.heap.rawPtr(srcPtr)
        let srcHdr = srcRaw.load(as: ChCellHeader.self)
        switch UInt32(srcHdr.kind) {
        case CH_CELL_ARRAY:
            guard visited.insert(srcPtr.raw).inserted else {
                throw VMError.foreignValue("Cyclic array cannot be cloned across runtimes")
            }
            defer { visited.remove(srcPtr.raw) }
            let ac = srcRaw.load(as: ChArrayCell.self)
            let len = Int(ac.header.extra)
            if ac.storage == 0 && len > 0 {
                return try allocSparseArray(length: ac.header.extra)
            }
            if ac.header.aux == UInt16(CH_ELEM_PACKED_DOUBLE) {
                let dstArr = try allocArray(capacity: Swift.max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_DOUBLE))
                if len > 0, ac.storage != 0, let dstPtr = dstArr.asPtr {
                    let srcSt = HeapPtr32(unchecked: ac.storage)
                    let srcDa = source.heap.rawPtr(srcSt).load(as: ChDoubleArrayCell.self)
                    let copyCount = min(len, Int(srcDa.len))
                    let dstAc = heap.rawPtr(dstPtr).assumingMemoryBound(to: ChArrayCell.self)
                    let dstSt = HeapPtr32(unchecked: dstAc.pointee.storage)
                    let dstDa = heap.rawPtr(dstSt).assumingMemoryBound(to: ChDoubleArrayCell.self)
                    if copyCount > 0 {
                        memcpy(
                            heap.rawPtr(dstSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                            source.heap.rawPtr(srcSt).advanced(by: MemoryLayout<ChDoubleArrayCell>.stride),
                            copyCount * 8
                        )
                    }
                    dstDa.pointee.len = UInt32(copyCount)
                    dstAc.pointee.header.extra = UInt32(len)
                }
                return dstArr
            }
            let dstArr = try allocArray(capacity: Swift.max(len, 4), elementsKind: UInt16(CH_ELEM_PACKED_SV))
            let mark = tempRoots.count
            let arrIdx = pushTempRoot(dstArr)
            defer { popTempRoots(to: mark) }
            if len > 0 && ac.storage != 0 {
                let srcSt = HeapPtr32(unchecked: ac.storage)
                let srcSa = source.heap.rawPtr(srcSt).load(as: ChSmallValueArrayCell.self)
                let count = min(len, Int(srcSa.len))
                let srcSlots = source.heap.rawPtr(srcSt)
                    .advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride)
                    .assumingMemoryBound(to: UInt32.self)
                for i in 0..<count {
                    let srcElem = source.heap.unpackSmallValue(SmallValue(raw: srcSlots[i]))
                    let dstElem = try cloneDirectFromDistinctVM(srcElem, source: source, visited: &visited, depth: depth + 1)
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: dstElem)
                }
                for _ in count..<len {
                    try arrayPush(arrayVal: tempRoot(at: arrIdx), element: .undefined)
                }
            }
            return tempRoot(at: arrIdx)

        case CH_CELL_OBJECT:
            guard visited.insert(srcPtr.raw).inserted else {
                throw VMError.foreignValue("Cyclic object cannot be cloned across runtimes")
            }
            defer { visited.remove(srcPtr.raw) }
            if source.shapes.hasLazyProps(srcHdr.extra) {
                let srcIdx = source.pushTempRoot(val)
                defer { source.popTempRoots(to: srcIdx) }
                try source.materializeAllLazyProperties(source.tempRoot(at: srcIdx))
                let curSrcPtr = source.tempRoot(at: srcIdx).asPtr!
                let curSrcHdr = source.heap.rawPtr(curSrcPtr).load(as: ChCellHeader.self)
                let ordered = source.shapes.orderedEntries(of: curSrcHdr.extra, enumerableOnly: true)
                let dstPtr = try allocObjectCell(inlineCap: UInt16(Swift.max(ordered.count, 4)))
                let mark = tempRoots.count
                let objIdx = pushTempRoot(.object(dstPtr))
                defer { popTempRoots(to: mark) }
                for (srcAtom, _) in ordered {
                    let key = source.atomName(srcAtom)
                    if key.hasPrefix(JSVM.symPrefix) || key.hasPrefix(JSVM.privPrefix) || key.hasPrefix(JSVM.internalPrefix) { continue }
                    let srcVal = try source.getPropertyThrowing(source.tempRoot(at: srcIdx), atomId: srcAtom)
                    let dstVal = try cloneDirectFromDistinctVM(srcVal, source: source, visited: &visited, depth: depth + 1)
                    try setProperty(tempRoot(at: objIdx), atomId: internAtom(key), value: dstVal)
                }
                return tempRoot(at: objIdx)
            }
            let ordered = source.shapes.orderedEntries(of: srcHdr.extra, enumerableOnly: true)
            let dstPtr = try allocObjectCell(inlineCap: UInt16(Swift.max(ordered.count, 4)))
            let mark = tempRoots.count
            let objIdx = pushTempRoot(.object(dstPtr))
            defer { popTempRoots(to: mark) }
            let srcObj = srcRaw.load(as: ChObjectCell.self)
            let srcInline = srcRaw.advanced(by: MemoryLayout<ChObjectCell>.stride).assumingMemoryBound(to: UInt32.self)
            for (srcAtom, slot) in ordered {
                let key = source.atomName(srcAtom)
                if key.hasPrefix(JSVM.symPrefix) || key.hasPrefix(JSVM.privPrefix) || key.hasPrefix(JSVM.internalPrefix) { continue }
                let srcVal: JSValue
                if slot < srcHdr.aux {
                    srcVal = source.heap.unpackSmallValue(SmallValue(raw: srcInline[Int(slot)]))
                } else if srcObj.overflow != 0 {
                    let ovfRaw = source.heap.rawPtr(HeapPtr32(unchecked: srcObj.overflow))
                    let ovfSlots = ovfRaw.advanced(by: MemoryLayout<ChSmallValueArrayCell>.stride).assumingMemoryBound(to: UInt32.self)
                    srcVal = source.heap.unpackSmallValue(SmallValue(raw: ovfSlots[(Int(slot) - Int(srcHdr.aux))]))
                } else {
                    srcVal = .undefined
                }
                if srcVal.isObject, let sp = srcVal.asPtr, !sp.isNull,
                   UInt32(source.heap.rawPtr(sp).load(as: ChCellHeader.self).kind) == CH_CELL_ACCESSOR {
                    continue
                }
                let dstVal = try cloneDirectFromDistinctVM(srcVal, source: source, visited: &visited, depth: depth + 1)
                try setProperty(tempRoot(at: objIdx), atomId: internAtom(key), value: dstVal)
            }
            return tempRoot(at: objIdx)

        case CH_CELL_ARRAY_BUFFER:
            let ab = srcRaw.load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.foreignValue("Detached ArrayBuffer cannot be cloned")
            }
            let len = Int(ab.header.extra)
            guard len > 0, let p = ab.data else {
                return try allocArrayBuffer(byteLength: 0)
            }
            return try allocArrayBuffer(copying: UnsafeBufferPointer(start: p, count: len))

        case CH_CELL_TYPED_ARRAY:
            let ta = srcRaw.load(as: ChTypedArrayCell.self)
            guard ta.buffer != 0 else {
                throw VMError.foreignValue("TypedArray has no backing ArrayBuffer")
            }
            let ab = source.heap.rawPtr(HeapPtr32(unchecked: ta.buffer)).load(as: ChArrayBufferCell.self)
            guard (ab.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.foreignValue("TypedArray with detached ArrayBuffer cannot be cloned")
            }
            let count = Int(ta.header.extra)
            let elemSize = Int(ch_typed_array_elem_size(ta.header.aux))
            let (dstTa, dstAb) = try allocTypedArray(kind: ta.header.aux, length: count)
            if count > 0, let srcData = ab.data, let dstAbPtr = dstAb.asPtr {
                let dstAbCell = heap.rawPtr(dstAbPtr).load(as: ChArrayBufferCell.self)
                if let dstData = dstAbCell.data {
                    memcpy(dstData, srcData.advanced(by: Int(ta.byteOffset)), count * elemSize)
                }
            }
            return dstTa

        default:
            throw VMError.foreignValue("Cell kind \(srcHdr.kind) cannot be cloned across runtimes")
        }
    }

    /// Zero-copy ownership transfer of an `ArrayBuffer` from `source` to `self`.
    ///
    /// Moves the underlying `ExternalBufferBox` directly into `self` with zero `memcpy` and
    /// immediately detaches the `ArrayBuffer` in `source` so the two runtimes never alias mutable memory.
    /// Rejects borrowed non-owning buffers (such as those created by `DetachedBufferScope.borrowUint8Array`).
    func transferArrayBuffer(_ bufferVal: JSValue, from source: JSVM) throws -> JSValue {
        try JSVM.withOrderedLocks(self, source) {
            source.syncFromC()
            try source.validateValueIfEnabled(bufferVal)
            guard bufferVal.isObject, let srcPtr0 = bufferVal.asPtr, !srcPtr0.isNull else {
                throw VMError.foreignValue("transferArrayBuffer requires an ArrayBuffer")
            }
            let srcRaw0 = source.heap.rawPtr(srcPtr0)
            let srcCell0 = srcRaw0.load(as: ChArrayBufferCell.self)
            guard UInt32(srcCell0.header.kind) == CH_CELL_ARRAY_BUFFER else {
                throw VMError.foreignValue("transferArrayBuffer requires an ArrayBuffer")
            }
            guard (srcCell0.header.flags & UInt8(CH_FLAG_DETACHED)) == 0 else {
                throw VMError.foreignValue("Cannot transfer an already-detached ArrayBuffer")
            }
            if (srcCell0.header.aux & UInt16(CH_AB_AUX_INLINE)) != 0 {
                let byteLen = Int(srcCell0.header.extra)
                let srcMark = source.tempRoots.count
                let srcIdx = source.pushTempRoot(bufferVal)
                defer { source.popTempRoots(to: srcMark) }
                let copyBytes: [UInt8]
                if byteLen > 0, let sp = srcCell0.data {
                    copyBytes = Array(UnsafeBufferPointer(start: sp, count: byteLen))
                } else {
                    copyBytes = []
                }
                let dstVal = try copyBytes.withUnsafeBufferPointer { buf in
                    try allocArrayBuffer(copying: buf)
                }
                let movedSrcPtr = source.tempRoot(at: srcIdx).asPtr!
                let movedSrcCell = source.heap.rawPtr(movedSrcPtr).assumingMemoryBound(to: ChArrayBufferCell.self)
                movedSrcCell.pointee.header.flags |= UInt8(CH_FLAG_DETACHED)
                movedSrcCell.pointee.header.extra = 0
                movedSrcCell.pointee.data = nil
                return dstVal
            }
            let extId = srcCell0.externalId
            guard extId != 0, let box = source.heap.externalBufferBox(id: extId) else {
                throw VMError.foreignValue("Borrowed non-owning ArrayBuffers cannot be transferred across runtimes")
            }
            if self !== source && !heap.canAcceptExternalBytes(box.byteLength) {
                throw HeapError.outOfMemory
            }

            // Root `bufferVal` in `source` before allocating in `self` so same-VM transfer survives GC.
            let srcMark = source.tempRoots.count
            let srcIdx = source.pushTempRoot(bufferVal)
            defer { source.popTempRoots(to: srcMark) }

            syncFromC()
            let dstPtr = try heap.alloc(bytes: MemoryLayout<ChArrayBufferCell>.stride, roots: self)
            syncToC()

            // Re-resolve source cell pointer in case `self === source` triggered GC above.
            let movedSrcPtr = source.tempRoot(at: srcIdx).asPtr!
            let movedSrcCell = source.heap.rawPtr(movedSrcPtr).assumingMemoryBound(to: ChArrayBufferCell.self)
            let curExtId = movedSrcCell.pointee.externalId
            guard let transferredBox = source.heap.takeExternalBuffer(id: curExtId) else {
                throw VMError.foreignValue("ArrayBuffer backing box was released before transfer")
            }

            // Detach source cell deterministically without freeing the transferred backing allocation.
            movedSrcCell.pointee.header.flags |= UInt8(CH_FLAG_DETACHED)
            movedSrcCell.pointee.header.extra = 0
            movedSrcCell.pointee.data = nil
            movedSrcCell.pointee.externalId = 0

            let newExtId = try heap.registerExternalBuffer(transferredBox)
            let isOld = !heap.isInNursery(dstPtr.raw)
            let dstCell = heap.rawPtr(dstPtr).assumingMemoryBound(to: ChArrayBufferCell.self)
            dstCell.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_ARRAY_BUFFER),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: 0,
                extra: UInt32(transferredBox.byteLength)
            )
            dstCell.pointee.externalId = newExtId
            dstCell.pointee.pad = 0
            dstCell.pointee.data = transferredBox.pointer
            heap.registerFinalizer(dstPtr)
            return .object(dstPtr)
        }
    }

    /// Zero-copy ownership transfer of a `TypedArray` (Uint8Array / Int32Array / Float64Array)
    /// from `source` to `self`, transferring its backing `ArrayBuffer` without copying bytes
    /// and detaching the source view's `ArrayBuffer`.
    func transferTypedArray(_ typedArrayVal: JSValue, from source: JSVM) throws -> JSValue {
        try JSVM.withOrderedLocks(self, source) {
            source.syncFromC()
            try source.validateValueIfEnabled(typedArrayVal)
            guard typedArrayVal.isObject, let taPtr = typedArrayVal.asPtr, !taPtr.isNull else {
                throw VMError.foreignValue("transferTypedArray requires a TypedArray")
            }
            let taCell = source.heap.rawPtr(taPtr).load(as: ChTypedArrayCell.self)
            guard UInt32(taCell.header.kind) == CH_CELL_TYPED_ARRAY, taCell.buffer != 0 else {
                throw VMError.foreignValue("transferTypedArray requires a TypedArray with a valid buffer")
            }
            let kind = taCell.header.aux
            let length = taCell.header.extra
            let byteOffset = taCell.byteOffset
            let srcBufVal = JSValue.object(HeapPtr32(unchecked: taCell.buffer))

            let dstBufVal = try transferArrayBuffer(srcBufVal, from: source)
            let mark = tempRoots.count
            let bufIdx = pushTempRoot(dstBufVal)
            defer { popTempRoots(to: mark) }

            syncFromC()
            let dstTaPtr = try heap.alloc(bytes: MemoryLayout<ChTypedArrayCell>.stride, roots: self)
            syncToC()

            let movedBuf = tempRoot(at: bufIdx).asPtr!
            let isOld = !heap.isInNursery(dstTaPtr.raw)
            let dstTa = heap.rawPtr(dstTaPtr).assumingMemoryBound(to: ChTypedArrayCell.self)
            dstTa.pointee.header = ChCellHeader(
                kind: UInt8(CH_CELL_TYPED_ARRAY),
                flags: isOld ? UInt8(CH_FLAG_OLD_GEN) : 0,
                aux: kind,
                extra: length
            )
            dstTa.pointee.buffer = movedBuf.raw
            dstTa.pointee.byteOffset = byteOffset
            heap.writeBarrier(container: dstTaPtr.raw, stored: .object(movedBuf))
            return .object(dstTaPtr)
        }
    }
}
